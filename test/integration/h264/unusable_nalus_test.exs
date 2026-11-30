defmodule Membrane.H264.UnusableNALusTest do
  @moduledoc false

  # Not async: a captured log also holds the lines of tests that run at the same time.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.Testing

  @stream "test/fixtures/h264/input-10-720p.h264"
  @stream_with_three_slices_per_picture "test/fixtures/h264/input-10-320x180-3-slices.h264"

  defp nalus(path) do
    path
    |> File.read!()
    |> :binary.split([<<0, 0, 0, 1>>, <<0, 0, 1>>], [:global])
    |> Enum.reject(&(&1 == <<>>))
  end

  defp type(<<_forbidden::1, _ref_idc::2, type::5, _rest::binary>>), do: type

  defp parse(nalus, parser_options \\ []) do
    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          child(:source, %Testing.Source{
            output: Enum.map(nalus, &(<<0, 0, 0, 1>> <> &1)),
            stream_format: %Membrane.H264{alignment: :nalu, stream_structure: :annexb}
          })
          |> child(:parser, struct!(Membrane.H264.Parser, parser_options))
          |> child(:sink, Testing.Sink)
      )

    assert_end_of_stream(pipeline, :sink, :input, 5_000)
    Testing.Pipeline.terminate(pipeline)
    received_access_units(pipeline)
  end

  defp received_access_units(pipeline) do
    receive do
      {Testing.Pipeline, ^pipeline, {:handle_child_notification, {{:buffer, buffer}, :sink}}} ->
        [buffer.payload | received_access_units(pipeline)]
    after
      0 -> []
    end
  end

  setup_all do
    nalus = nalus(@stream)
    %{nalus: nalus, access_units: parse(nalus)}
  end

  test "a parameter set given in the options that cannot be parsed does not stop the stream",
       %{nalus: nalus, access_units: access_units} do
    for options <- [
          [spss: [<<0x67, 1, 2>>]],
          [ppss: [<<0x68>>]],
          [spss: [<<0x67, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF>>], ppss: [<<0x68>>]]
        ] do
      {parsed, log} = with_log(fn -> parse(nalus, options) end)

      assert parsed == access_units
      assert log =~ ~r/Failed to parse a [sp]ps NALu/
    end
  end

  test "a parameter set given in the options with start codes around it is used without them",
       %{nalus: nalus} do
    {parameter_sets, rest} = Enum.split_with(nalus, &(type(&1) in [7, 8]))
    {spss, ppss} = parameter_sets |> Enum.uniq() |> Enum.split_with(&(type(&1) == 7))
    access_units = parse(rest, spss: spss, ppss: ppss)
    assert access_units != []

    for wrap <- [
          &(<<0, 0, 0, 1>> <> &1),
          &(&1 <> <<0, 0, 0, 1>>),
          &(<<0, 0, 1>> <> &1 <> <<0, 0, 1>>)
        ] do
      {parsed, log} =
        with_log(fn -> parse(rest, spss: Enum.map(spss, wrap), ppss: Enum.map(ppss, wrap)) end)

      assert parsed == access_units
      assert log =~ "Removed an Annex B start code from a parameter set"
    end
  end

  test "a parameter set in the stream that cannot be parsed does not cost an access unit",
       %{nalus: nalus, access_units: access_units} do
    {head, tail} = Enum.split(nalus, 20)

    {parsed, log} =
      with_log(fn ->
        parse(head ++ [<<0x67, 1, 2>>, <<0x68>>] ++ tail, skip_until_keyframe: false)
      end)

    assert parsed == access_units
    assert log =~ "Failed to parse a sps NALu"
    assert log =~ "Failed to parse a pps NALu"
  end

  describe "a slice that cannot be parsed, in an access unit with other slices," do
    setup do
      nalus = nalus(@stream_with_three_slices_per_picture)

      # the second slice of the second picture, cut down to its header
      {_slice, index} =
        nalus |> Enum.with_index() |> Enum.filter(&(type(elem(&1, 0)) in [1, 5])) |> Enum.at(4)

      %{nalus: nalus, index: index, damaged: List.update_at(nalus, index, &binary_part(&1, 0, 1))}
    end

    test "is left out of its access unit by default", ctx do
      {parsed, log} = with_log(fn -> parse(ctx.damaged) end)

      assert parsed == parse(List.delete_at(ctx.nalus, ctx.index))
      assert log =~ "Failed to parse a non_idr NALu"
    end

    test "has its access unit dropped when damaged_slice_policy is :drop_access_unit", ctx do
      {parsed, log} =
        with_log(fn -> parse(ctx.damaged, damaged_slice_policy: :drop_access_unit) end)

      assert parsed == List.delete_at(parse(ctx.nalus), 1)
      assert log =~ "Dropping an access unit containing NALus that failed to parse"
    end
  end

  test "an empty NAL unit is ignored", %{nalus: nalus, access_units: access_units} do
    {head, tail} = Enum.split(nalus, 20)

    {parsed, log} = with_log(fn -> parse([<<>>] ++ head ++ [<<>>] ++ tail) end)

    assert parsed == access_units

    assert [_first, _second, _rest] =
             String.split(log, "Ignoring a NALu too short to hold a header")

    assert [_before, _after] = String.split(log, "Further ones will be logged at the debug level")
  end
end
