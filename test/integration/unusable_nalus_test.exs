defmodule Membrane.H26x.UnusableNALusTest do
  @moduledoc false

  # Not async: a captured log also holds the lines of tests that run at the same time.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.Testing

  @codecs [
    %{
      parser: Membrane.H264.Parser,
      stream_format: %Membrane.H264{alignment: :nalu, stream_structure: :annexb},
      stream: "test/fixtures/h264/input-10-720p.h264",
      stream_with_three_slices_per_picture: "test/fixtures/h264/input-10-320x180-3-slices.h264",
      nalu_header_size: 1,
      slice_types: [1, 5],
      parameter_sets: [
        %{name: "sps", option: :spss, type: 7, unparsable: [<<0x67, 1, 2>>]},
        %{name: "pps", option: :ppss, type: 8, unparsable: [<<0x68>>]}
      ]
    },
    %{
      parser: Membrane.H265.Parser,
      stream_format: %Membrane.H265{alignment: :nalu, stream_structure: :annexb},
      stream: "test/fixtures/h265/input-10-1920x1080.h265",
      stream_with_three_slices_per_picture: "test/fixtures/h265/input-8-2K.h265",
      nalu_header_size: 2,
      slice_types: 0..31,
      parameter_sets: [
        %{
          name: "vps",
          option: :vpss,
          type: 32,
          unparsable: [<<0x40, 0x01, 1, 2>>, <<0x40, 0x01>>]
        },
        %{
          name: "sps",
          option: :spss,
          type: 33,
          unparsable: [<<0x42, 0x01, 1, 2>>, <<0x42, 0x01>>]
        },
        %{name: "pps", option: :ppss, type: 34, unparsable: [<<0x44, 0x01>>]}
      ]
    }
  ]

  defp nalus(path) do
    path
    |> File.read!()
    |> :binary.split([<<0, 0, 0, 1>>, <<0, 0, 1>>], [:global])
    |> Enum.reject(&(&1 == <<>>))
  end

  defp nalu_type(%{parser: Membrane.H264.Parser}, nalu) do
    <<_forbidden::1, _ref_idc::2, type::5, _rest::binary>> = nalu
    type
  end

  defp nalu_type(%{parser: Membrane.H265.Parser}, nalu) do
    <<_forbidden::1, type::6, _rest::bitstring>> = nalu
    type
  end

  defp parse(codec, nalus, parser_options \\ []) do
    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          child(:source, %Testing.Source{
            output: Enum.map(nalus, &(<<0, 0, 0, 1>> <> &1)),
            stream_format: codec.stream_format
          })
          |> child(:parser, struct!(codec.parser, parser_options))
          |> child(:sink, Testing.Sink)
      )

    assert_end_of_stream(pipeline, :sink, :input, 5_000)
    Testing.Pipeline.terminate(pipeline)
    received_access_units(pipeline)
  end

  defp received_access_units(pipeline, acc \\ []) do
    receive do
      {Testing.Pipeline, ^pipeline, {:handle_child_notification, {{:buffer, buffer}, :sink}}} ->
        received_access_units(pipeline, [buffer.payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp slice_indexes(codec, nalus) do
    nalus
    |> Enum.with_index()
    |> Enum.filter(fn {nalu, _index} -> nalu_type(codec, nalu) in codec.slice_types end)
    |> Enum.map(fn {_nalu, index} -> index end)
  end

  defp header_only(codec, nalu), do: binary_part(nalu, 0, codec.nalu_header_size)

  defp damage_second_slice_of_second_picture(codec) do
    nalus = nalus(codec.stream_with_three_slices_per_picture)

    [_first_picture, [_first_slice, second_slice, _third_slice] | _other_pictures] =
      codec |> slice_indexes(nalus) |> Enum.chunk_every(3)

    damaged = List.update_at(nalus, second_slice, &header_only(codec, &1))
    %{nalus: nalus, damaged_slice_index: second_slice, damaged: damaged}
  end

  setup %{codec: codec} do
    nalus = nalus(codec.stream)
    %{nalus: nalus, access_units: parse(codec, nalus)}
  end

  for codec <- @codecs do
    describe inspect(codec.parser) do
      @describetag codec: codec

      test "a parameter set given in the options that cannot be parsed does not stop the stream",
           %{codec: codec, nalus: nalus, access_units: access_units} do
        all = Enum.map(codec.parameter_sets, &{&1.option, &1.unparsable})

        Enum.each([all | Enum.map(all, &[&1])], fn options ->
          {parsed, log} = with_log(fn -> parse(codec, nalus, options) end)

          assert parsed == access_units
          assert log =~ ~r/Failed to parse a [vsp]ps NALu/
        end)
      end

      test "a parameter set given in the options with start codes around it is used without them",
           %{codec: codec, nalus: nalus} do
        types = Enum.map(codec.parameter_sets, & &1.type)
        {parameter_sets, rest} = Enum.split_with(nalus, &(nalu_type(codec, &1) in types))

        options =
          Enum.map(codec.parameter_sets, fn %{option: option, type: type} ->
            {option,
             parameter_sets |> Enum.filter(&(nalu_type(codec, &1) == type)) |> Enum.uniq()}
          end)

        access_units = parse(codec, rest, options)
        assert access_units != []

        Enum.each(
          [
            &(<<0, 0, 0, 1>> <> &1),
            &(&1 <> <<0, 0, 0, 1>>),
            &(<<0, 0, 1>> <> &1 <> <<0, 0, 1>>)
          ],
          fn wrap ->
            wrapped = Enum.map(options, fn {option, sets} -> {option, Enum.map(sets, wrap)} end)
            {parsed, log} = with_log(fn -> parse(codec, rest, wrapped) end)

            assert parsed == access_units
            assert log =~ "Removed an Annex B start code from a parameter set"
          end
        )
      end

      test "a parameter set in the stream that cannot be parsed does not cost an access unit",
           %{codec: codec, nalus: nalus, access_units: access_units} do
        {head, tail} = Enum.split(nalus, 8)
        unparsable = Enum.flat_map(codec.parameter_sets, & &1.unparsable)

        {parsed, log} =
          with_log(fn ->
            parse(codec, head ++ unparsable ++ tail, skip_until_keyframe: false)
          end)

        assert parsed == access_units

        Enum.each(codec.parameter_sets, fn %{name: name} ->
          assert log =~ "Failed to parse a #{name} NALu"
        end)
      end

      test "a slice that cannot be parsed is left out of its access unit by default",
           %{codec: codec} do
        %{nalus: nalus, damaged_slice_index: index, damaged: damaged} =
          damage_second_slice_of_second_picture(codec)

        {parsed, log} = with_log(fn -> parse(codec, damaged) end)

        assert parsed == parse(codec, List.delete_at(nalus, index))
        assert log =~ ~r/Failed to parse a (non_idr|trail_r) NALu/
      end

      test "a slice that cannot be parsed has its access unit dropped " <>
             "when damaged_slice_policy is :drop_access_unit",
           %{codec: codec} do
        %{nalus: nalus, damaged: damaged} = damage_second_slice_of_second_picture(codec)

        {parsed, log} =
          with_log(fn -> parse(codec, damaged, damaged_slice_policy: :drop_access_unit) end)

        [first_picture, _second_picture | other_pictures] = parse(codec, nalus)
        assert parsed == [first_picture | other_pictures]
        assert log =~ "Dropping an access unit containing NALus that failed to parse"
      end

      test "a NAL unit too short to hold a header is ignored",
           %{codec: codec, nalus: nalus, access_units: access_units} do
        {head, tail} = Enum.split(nalus, 8)
        too_short = binary_part(hd(nalus), 0, codec.nalu_header_size - 1)

        {parsed, log} = with_log(fn -> parse(codec, [<<>>] ++ head ++ [too_short] ++ tail) end)

        assert parsed == access_units

        assert [_first, _second, _rest] =
                 String.split(log, "Ignoring a NALu too short to hold a header")

        assert [_before, _after] =
                 String.split(log, "Further ones will be logged at the debug level")
      end
    end
  end
end
