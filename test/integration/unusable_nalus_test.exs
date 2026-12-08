defmodule Membrane.H26x.UnusableNALusTest do
  @moduledoc false

  # with_log/1 also catches logs of tests running in parallel, so this can't be async
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.Buffer
  alias Membrane.Testing

  @start_code <<0, 0, 0, 1>>
  @short_start_code <<0, 0, 1>>
  @bytestream %Membrane.RemoteStream{}
  @slices_per_picture 3

  @codecs [
    %{
      parser: Membrane.H264.Parser,
      stream_format: %Membrane.H264{alignment: :nalu, stream_structure: :annexb},
      stream: "test/fixtures/h264/input-10-720p.h264",
      stream_with_three_slices_per_picture: "test/fixtures/h264/input-10-320x180-3-slices.h264",
      nalu_header_size: 1,
      slice_nalu_types: [1, 5],
      parameter_sets: [
        %{name: "sps", option: :spss, nalu_type: 7},
        %{name: "pps", option: :ppss, nalu_type: 8}
      ]
    },
    %{
      parser: Membrane.H265.Parser,
      stream_format: %Membrane.H265{alignment: :nalu, stream_structure: :annexb},
      stream: "test/fixtures/h265/input-10-1920x1080.h265",
      stream_with_three_slices_per_picture: "test/fixtures/h265/input-8-2K.h265",
      nalu_header_size: 2,
      slice_nalu_types: 0..31,
      parameter_sets: [
        %{name: "vps", option: :vpss, nalu_type: 32},
        %{name: "sps", option: :spss, nalu_type: 33},
        %{name: "pps", option: :ppss, nalu_type: 34}
      ]
    }
  ]

  defp nalus(path) do
    path
    |> File.read!()
    |> :binary.split([@start_code, @short_start_code], [:global])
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
    codec
    |> parse_buffers(codec.stream_format, nalu_buffers(nalus), parser_options)
    |> Enum.map(& &1.payload)
  end

  defp nalu_buffers(nalus), do: nalus |> Enum.map(&%Buffer{payload: @start_code <> &1})

  defp parse_buffers(codec, stream_format, buffers, parser_options) do
    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          child(:source, %Testing.Source{output: buffers, stream_format: stream_format})
          |> child(:parser, struct!(codec.parser, parser_options))
          |> child(:sink, Testing.Sink)
      )

    assert_end_of_stream(pipeline, :sink, :input, 5_000)
    Testing.Pipeline.terminate(pipeline)
    received_buffers(pipeline)
  end

  defp received_buffers(pipeline, acc \\ []) do
    receive do
      {Testing.Pipeline, ^pipeline, {:handle_child_notification, {{:buffer, buffer}, :sink}}} ->
        received_buffers(pipeline, [buffer | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp parse_generating_timestamps(codec, nalus, parser_options \\ []) do
    parser_options = [generate_best_effort_timestamps: %{framerate: {30, 1}}] ++ parser_options
    parse_buffers(codec, @bytestream, nalu_buffers(nalus), parser_options)
  end

  defp parse_inferring_dts(codec, nalus, pts_of_pictures) do
    buffers =
      nalus
      |> nalu_buffers()
      |> Enum.zip_with(picture_indexes(codec, nalus), fn buffer, picture_index ->
        %{buffer | pts: Enum.at(pts_of_pictures, picture_index)}
      end)

    parse_buffers(codec, codec.stream_format, buffers, infer_dts_from_pts: true)
  end

  defp timestamps(buffers), do: buffers |> Enum.map(&{&1.pts, &1.dts})

  defp header_only(codec, nalu), do: binary_part(nalu, 0, codec.nalu_header_size)

  defp parameter_set?(codec, nalu) do
    parameter_set_nalu_types = codec.parameter_sets |> Enum.map(& &1.nalu_type)
    nalu_type(codec, nalu) in parameter_set_nalu_types
  end

  defp parameter_sets_as_parser_options(codec, nalus) do
    codec.parameter_sets
    |> Enum.map(fn %{option: option, nalu_type: type} ->
      parameter_sets = nalus |> Enum.filter(&(nalu_type(codec, &1) == type)) |> Enum.uniq()
      {option, parameter_sets}
    end)
  end

  defp update_parameter_sets(parser_options, fun) do
    parser_options
    |> Enum.map(fn {option, parameter_sets} ->
      {option, parameter_sets |> Enum.map(fun)}
    end)
  end

  defp unparsable_parameter_sets_as_parser_options(codec, nalus) do
    codec
    |> parameter_sets_as_parser_options(nalus)
    |> update_parameter_sets(&header_only(codec, &1))
  end

  defp insert_in_the_middle(nalus, inserted_nalus) do
    {first_half, second_half} = Enum.split(nalus, div(length(nalus), 2))
    first_half ++ inserted_nalus ++ second_half
  end

  defp slice_indexes(codec, nalus) do
    nalus
    |> Enum.with_index()
    |> Enum.filter(fn {nalu, _index} -> nalu_type(codec, nalu) in codec.slice_nalu_types end)
    |> Enum.map(fn {_nalu, index} -> index end)
  end

  defp picture_indexes(codec, nalus) do
    slice_indexes = slice_indexes(codec, nalus)

    nalus
    |> Enum.with_index()
    |> Enum.map(fn {_nalu, index} ->
      slices_before = slice_indexes |> Enum.count(&(&1 < index))
      div(slices_before, @slices_per_picture)
    end)
  end

  defp damage_second_slice_of_first_picture(codec), do: damage_second_slice(codec, 0)
  defp damage_second_slice_of_second_picture(codec), do: damage_second_slice(codec, 1)

  defp damage_second_slice(codec, picture_index) do
    nalus = nalus(codec.stream_with_three_slices_per_picture)

    [_first_slice, second_slice, _third_slice] =
      codec
      |> slice_indexes(nalus)
      |> Enum.chunk_every(@slices_per_picture)
      |> Enum.at(picture_index)

    damaged = List.update_at(nalus, second_slice, &header_only(codec, &1))
    %{nalus: nalus, damaged_slice_index: second_slice, damaged: damaged}
  end

  defp occurrences(log, message), do: length(String.split(log, message)) - 1

  setup %{codec: codec} do
    nalus = nalus(codec.stream)
    %{nalus: nalus, access_units: parse(codec, nalus)}
  end

  for codec <- @codecs do
    describe inspect(codec.parser) do
      @describetag codec: codec

      test "a parameter set given in the options that cannot be parsed does not stop the stream",
           %{codec: codec, nalus: nalus, access_units: access_units} do
        all_unparsable = unparsable_parameter_sets_as_parser_options(codec, nalus)
        each_kind_alone = all_unparsable |> Enum.map(fn option -> [option] end)

        [all_unparsable | each_kind_alone]
        |> Enum.each(fn parser_options ->
          {parsed, log} = with_log(fn -> parse(codec, nalus, parser_options) end)

          assert parsed == access_units
          assert log =~ ~r/Failed to parse a [vsp]ps NALu/
        end)
      end

      test "a parameter set given in the options with a start code in front of it or behind it is used",
           %{codec: codec, nalus: nalus} do
        {parameter_sets, other_nalus} = Enum.split_with(nalus, &parameter_set?(codec, &1))
        parser_options = parameter_sets_as_parser_options(codec, parameter_sets)

        access_units = parse(codec, other_nalus, parser_options)
        assert access_units != []

        [
          {@start_code, <<>>},
          {<<>>, @start_code}
        ]
        |> Enum.each(fn {prefix, suffix} ->
          with_start_codes = update_parameter_sets(parser_options, &(prefix <> &1 <> suffix))
          {parsed, _log} = with_log(fn -> parse(codec, other_nalus, with_start_codes) end)

          assert parsed == access_units
        end)
      end

      test "a parameter set in the stream that cannot be parsed does not cost an access unit",
           %{codec: codec, nalus: nalus, access_units: access_units} do
        unparsable =
          codec
          |> unparsable_parameter_sets_as_parser_options(nalus)
          |> Enum.flat_map(fn {_option, parameter_sets} -> parameter_sets end)

        {parsed, log} =
          with_log(fn -> parse(codec, insert_in_the_middle(nalus, unparsable)) end)

        assert parsed == access_units

        codec.parameter_sets
        |> Enum.each(fn %{name: name} ->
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

      test "a slice of the first access unit that cannot be parsed " <>
             "does not change the generated timestamps",
           %{codec: codec} do
        %{nalus: nalus, damaged: damaged} = damage_second_slice_of_first_picture(codec)

        {parsed, _log} = with_log(fn -> parse_generating_timestamps(codec, damaged) end)

        assert timestamps(parsed) == codec |> parse_generating_timestamps(nalus) |> timestamps()
      end

      test "timestamps are generated for a stream that lost its first access unit " <>
             "to a slice that cannot be parsed",
           %{codec: codec, nalus: nalus} do
        [first_slice | _other_slices] = slice_indexes(codec, nalus)
        damaged = List.update_at(nalus, first_slice, &header_only(codec, &1))
        without_first_picture = List.delete_at(nalus, first_slice)

        expected_timestamps =
          codec
          |> parse_generating_timestamps(without_first_picture, skip_until_keyframe: false)
          |> timestamps()

        assert Enum.count(expected_timestamps) == Enum.count(slice_indexes(codec, nalus)) - 1

        [:drop_nalu, :drop_access_unit]
        |> Enum.each(fn policy ->
          parser_options = [skip_until_keyframe: false, damaged_slice_policy: policy]

          {parsed, _log} =
            with_log(fn -> parse_generating_timestamps(codec, damaged, parser_options) end)

          assert timestamps(parsed) == expected_timestamps
        end)
      end

      test "a slice of the first access unit that cannot be parsed " <>
             "does not change the DTS inferred from PTS",
           %{codec: codec} do
        %{nalus: nalus, damaged: damaged} = damage_second_slice_of_first_picture(codec)
        pts_of_pictures = codec |> parse_generating_timestamps(nalus) |> Enum.map(& &1.pts)

        {parsed, _log} =
          with_log(fn -> parse_inferring_dts(codec, damaged, pts_of_pictures) end)

        assert timestamps(parsed) ==
                 codec |> parse_inferring_dts(nalus, pts_of_pictures) |> timestamps()
      end

      test "a NAL unit too short to hold a header is ignored",
           %{codec: codec, nalus: nalus, access_units: access_units} do
        empty_nalu = <<>>
        nalu_with_incomplete_header = binary_part(hd(nalus), 0, codec.nalu_header_size - 1)

        {parsed, log} =
          with_log(fn ->
            parse(codec, [empty_nalu | insert_in_the_middle(nalus, [nalu_with_incomplete_header])])
          end)

        assert parsed == access_units
        assert occurrences(log, "Ignoring a NALu too short to hold a header") == 2
        assert occurrences(log, "Further ones will be logged at the debug level") == 1
      end
    end
  end
end
