defmodule Membrane.H26x.ParsingEngine do
  @moduledoc """
  Membrane-agnostic H26x parsing engine.

  Splits incoming payloads into NAL units, parses them and groups them into
  access units, optionally generating best-effort timestamps. The access units
  are returned interleaved with parameter set change notifications - see
  `t:event/0`. NALus that failed to parse are left out of their access units.
  Access units with no VCL NALu are dropped (their parameter sets are still
  taken into account), and so are the ones with a VCL NALu that failed to parse
  if `:damaged_slice_policy` is `:drop_access_unit`. Depending on the configured output
  stream structure, the engine also repeats the active parameter sets on keyframes or strips them from
  the access units altogether (for the structures carrying them out-of-band).
  Codec-specific behaviour is selected via the `:codec` field of `t:config/0`.
  """

  require Membrane.Logger

  alias Membrane.H26x.{AccessUnit, NALu, Utils}

  alias Membrane.H26x.ParsingEngine.{
    AUSplitter,
    AUTimestampGenerator,
    NALuParser,
    NALuSplitter,
    ParameterSetCache
  }

  @type codec :: :h264 | :h265

  @typedoc """
  Structure of the H26x stream - either Annex B, where the NALus are separated by
  a start code (`0x(00)000001`), or length-prefixed (as described in *ISO/IEC 14496-15*),
  where each NALu is prefixed with its length.
  """
  @type stream_structure ::
          :annexb
          | {codec_tag :: :avc1 | :avc3 | :hvc1 | :hev1, nalu_length_size :: pos_integer()}

  @typedoc """
  Structure of the H26x stream in the raw form transferred out-of-band: either `:annexb`,
  or a codec tag along with a Decoder Configuration Record binary carrying the stream's
  parameter sets (`nil` if no SPS has been seen yet, so no DCR can be generated).
  """
  @type raw_stream_structure ::
          :annexb
          | {codec_tag :: :avc1 | :avc3 | :hvc1 | :hev1, dcr :: binary() | nil}

  @typedoc """
  The structure of the input stream.

  For the length-prefixed structures (`:avc1`, `:avc3`, `:hvc1`, `:hev1`), instead of the
  NALu length size, a Decoder Configuration Record binary (e.g. coming from an MP4 container)
  may be provided - the NALu length size is then read from it and the parameter sets it
  carries are scheduled to be parsed before the first pushed payload.
  """
  @type input_stream_structure ::
          stream_structure()
          | {codec_tag :: :avc1 | :avc3 | :hvc1 | :hev1, dcr :: binary()}

  @typedoc """
  Alignment of the payloads fed to the engine - an arbitrary stream of bytes (`:bytestream`),
  a single NAL unit per payload (`:nalu`) or a whole access unit per payload (`:au`).
  """
  @type input_alignment :: :bytestream | :nalu | :au

  @typedoc """
  An item of the engine's output.

  Access units (see `t:Membrane.H26x.AccessUnit.t/0`) are interleaved with parameter
  set change notifications: whenever the set of active parameter sets changes, a
  `:parameter_sets` event is emitted right before the access unit that introduced
  the change. The event carries all the parameter sets active at that point of the
  stream (the most recent set per parameter set type and id) and the raw output
  stream structure (see `t:raw_stream_structure/0`) - for the length-prefixed
  output stream structures its Decoder Configuration Record is generated out of
  the active parameter sets.
  """
  @type event ::
          {:access_unit, AccessUnit.t()}
          | {:parameter_sets,
             %{output_raw_stream_structure: raw_stream_structure(), active: [NALu.t()]}}

  @typedoc """
  If set to a map, timestamps are generated based on the provided constant framerate
  (available only for the `:bytestream` input alignment). `:add_dts_offset` shifts DTS values so that
  they don't exceed PTS values, defaults to `true`.
  """
  @type generate_best_effort_timestamps ::
          false
          | %{
              :framerate => {frames :: pos_integer(), seconds :: pos_integer()},
              optional(:add_dts_offset) => boolean()
            }

  @typedoc """
  If `true`, missing DTS values are inferred from PTS and the Picture Order Count.
  Cannot be combined with `:generate_best_effort_timestamps`.
  """
  @type infer_dts_from_pts :: boolean()

  @typedoc """
  Determines what happens to an access unit with a VCL NALu that failed to parse:
  with `:drop_nalu` only that NALu is left out and the rest of the access unit is
  returned, with `:drop_access_unit` the whole access unit is dropped.
  """
  @type damaged_slice_policy :: :drop_nalu | :drop_access_unit

  @typedoc """
  Configuration of the parsing engine:
  * `:codec` - the codec of the parsed stream, either `:h264` or `:h265`.
  * `:input_stream_structure` - see `t:input_stream_structure/0`.
  * `:input_alignment` - see `t:input_alignment/0`.
  * `:output_stream_structure` - the stream structure the output access units are
    intended for. Determines how the parameter sets are handled: for the structures
    carrying them out-of-band (`:avc1`, `:hvc1`) they are stripped from the access
    units and carried solely by the DCRs of the `:parameter_sets` events. Defaults
    to the input stream structure.
  * `:repeat_parameter_sets` - if `true`, all the active parameter sets are attached
    to each keyframe access unit. Takes no effect for the `:avc1` and `:hvc1` output
    stream structures, where the parameter sets travel out-of-band. Defaults to `false`.
  * `:initial_parameter_sets` - raw (unprefixed) payloads of parameter sets absent from
    the stream, scheduled to be parsed before the first pushed payload. Defaults to `[]`.
  * `:generate_best_effort_timestamps` - see `t:generate_best_effort_timestamps/0`.
    Defaults to `false`.
  * `:infer_dts_from_pts` - see `t:infer_dts_from_pts/0`. Defaults to `false`.
  * `:damaged_slice_policy` - see `t:damaged_slice_policy/0`. Defaults to `:drop_nalu`.
  """
  @type config :: %{
          :codec => codec(),
          :input_stream_structure => input_stream_structure(),
          :input_alignment => input_alignment(),
          optional(:output_stream_structure) => stream_structure() | nil,
          optional(:repeat_parameter_sets) => boolean(),
          optional(:initial_parameter_sets) => [binary()],
          optional(:generate_best_effort_timestamps) => generate_best_effort_timestamps(),
          optional(:infer_dts_from_pts) => infer_dts_from_pts(),
          optional(:damaged_slice_policy) => damaged_slice_policy()
        }

  @opaque t :: %__MODULE__{
            codec: codec(),
            nalu_splitter: NALuSplitter.t(),
            nalu_parser: NALuParser.t(),
            au_splitter: AUSplitter.t(),
            au_timestamp_generator: AUTimestampGenerator.state(),
            parameter_set_cache: ParameterSetCache.t(),
            input_alignment: input_alignment(),
            input_stream_structure: stream_structure(),
            output_stream_structure: stream_structure(),
            repeat_parameter_sets: boolean(),
            damaged_slice_policy: damaged_slice_policy(),
            previous_buffer_timestamps: NALu.timestamps() | nil,
            pending_parameter_sets: [binary()],
            nalu_parser_mod: module(),
            au_splitter_mod: module(),
            au_timestamp_generator_mod: module()
          }

  @enforce_keys [
    :codec,
    :nalu_splitter,
    :nalu_parser,
    :au_splitter,
    :au_timestamp_generator,
    :parameter_set_cache,
    :input_alignment,
    :input_stream_structure,
    :output_stream_structure,
    :repeat_parameter_sets,
    :damaged_slice_policy,
    :nalu_parser_mod,
    :au_splitter_mod,
    :au_timestamp_generator_mod
  ]
  defstruct @enforce_keys ++ [previous_buffer_timestamps: nil, pending_parameter_sets: []]

  @doc """
  Creates a parser for the given input stream structure and alignment.

  Raises an `ArgumentError` if the configured codec is not supported.
  """
  @spec new(config()) :: t()
  def new(%{codec: codec} = config) when codec in [:h264, :h265] do
    {input_stream_structure, parameter_sets} =
      resolve_input_stream_structure(config.codec, config.input_stream_structure)

    generate_best_effort_timestamps = Map.get(config, :generate_best_effort_timestamps, false)

    timestamp_mode =
      case {generate_best_effort_timestamps, Map.get(config, :infer_dts_from_pts, false)} do
        {false, false} ->
          :passthrough

        {false, true} ->
          :infer_dts_from_pts

        {_config, false} ->
          :generate_best_effort_timestamps

        {_config, true} ->
          raise ArgumentError,
                ":infer_dts_from_pts cannot be combined with :generate_best_effort_timestamps"
      end

    au_timestamp_generator =
      AUTimestampGenerator.new(
        au_timestamp_generator_mod(codec),
        timestamp_mode,
        generate_best_effort_timestamps || %{}
      )

    %__MODULE__{
      codec: codec,
      nalu_splitter: NALuSplitter.new(input_stream_structure),
      nalu_parser: NALuParser.new(input_stream_structure),
      au_splitter: AUSplitter.new(),
      au_timestamp_generator: au_timestamp_generator,
      parameter_set_cache: ParameterSetCache.new(),
      input_alignment: config.input_alignment,
      input_stream_structure: input_stream_structure,
      output_stream_structure:
        Map.get(config, :output_stream_structure) || input_stream_structure,
      repeat_parameter_sets: Map.get(config, :repeat_parameter_sets, false),
      damaged_slice_policy: Map.get(config, :damaged_slice_policy, :drop_nalu),
      nalu_parser_mod: nalu_parser_mod(config.codec),
      au_splitter_mod: au_splitter_mod(config.codec),
      au_timestamp_generator_mod: au_timestamp_generator_mod(config.codec)
    }
    |> prepend_parameter_sets(Map.get(config, :initial_parameter_sets, []) ++ parameter_sets)
  end

  def new(config) do
    raise ArgumentError,
          "Unsupported codec: #{inspect(config[:codec])}. The supported codecs are :h264 and :h265."
  end

  @spec resolve_input_stream_structure(codec(), input_stream_structure()) ::
          {stream_structure(), [binary()]}
  defp resolve_input_stream_structure(codec, {codec_tag, dcr}) when is_binary(dcr) do
    dcr = dcr_module(codec).parse(dcr)
    {{codec_tag, dcr.nalu_length_size}, dcr_parameter_sets(codec, dcr)}
  end

  defp resolve_input_stream_structure(_codec, stream_structure), do: {stream_structure, []}

  defp dcr_parameter_sets(:h264, dcr), do: dcr.spss ++ dcr.ppss
  defp dcr_parameter_sets(:h265, dcr), do: dcr.vpss ++ dcr.spss ++ dcr.ppss

  @spec keyframe?(codec(), AUSplitter.access_unit()) :: boolean()
  defp keyframe?(codec, nalus),
    do: Enum.any?(nalus, &(&1.type in keyframe_nalu_types(codec)))

  defp keyframe_nalu_types(:h264), do: [:idr]

  defp keyframe_nalu_types(:h265),
    do: [:bla_w_lp, :bla_w_radl, :bla_n_lp, :idr_w_radl, :idr_n_lp, :cra]

  defp dcr_module(:h264), do: Membrane.H264.DecoderConfigurationRecord
  defp dcr_module(:h265), do: Membrane.H265.DecoderConfigurationRecord

  defp nalu_parser_mod(:h264), do: Membrane.H264.NALuParser
  defp nalu_parser_mod(:h265), do: Membrane.H265.NALuParser

  defp au_splitter_mod(:h264), do: Membrane.H264.AUSplitter
  defp au_splitter_mod(:h265), do: Membrane.H265.AUSplitter

  defp au_timestamp_generator_mod(:h264), do: Membrane.H264.AUTimestampGenerator
  defp au_timestamp_generator_mod(:h265), do: Membrane.H265.AUTimestampGenerator

  @doc """
  Changes the input alignment and stream structure, keeping the accumulated parsing
  state. If the input configuration actually changed, the engine is flushed first
  (see `flush/1`) and the resulting events are returned. When the new structure
  carries a Decoder Configuration Record, the parameter sets it holds are scheduled
  to be parsed, skipping the ones already active in the stream.

  Raises if the input stream structure differs fundamentally from the current one -
  the only change allowed mid-stream is the NALu length size of a length-prefixed
  structure.
  """
  @spec reconfigure_input(t(), input_alignment(), input_stream_structure()) ::
          {[event()], t()} | no_return()
  def reconfigure_input(engine, input_alignment, input_stream_structure) do
    {input_stream_structure, parameter_sets} =
      resolve_input_stream_structure(engine.codec, input_stream_structure)

    if not input_stream_structure_change_allowed?(
         input_stream_structure,
         engine.input_stream_structure
       ) do
      raise """
        Input stream structure cannot be changed
        from: #{inspect(engine.input_stream_structure)}
        to: #{inspect(input_stream_structure)} during the stream.
      """
    end

    {events, engine} =
      if input_alignment != engine.input_alignment or
           input_stream_structure != engine.input_stream_structure,
         do: flush(engine),
         else: {[], engine}

    engine = %{
      engine
      | input_alignment: input_alignment,
        input_stream_structure: input_stream_structure,
        nalu_splitter: %{engine.nalu_splitter | input_stream_structure: input_stream_structure},
        nalu_parser: %{engine.nalu_parser | input_stream_structure: input_stream_structure}
    }

    active_payloads = Enum.map(engine.parameter_set_cache, & &1.payload)
    {events, prepend_parameter_sets(engine, parameter_sets -- active_payloads)}
  end

  defp input_stream_structure_change_allowed?(:annexb, :annexb), do: true
  defp input_stream_structure_change_allowed?({tag, _new_len}, {tag, _old_len}), do: true
  defp input_stream_structure_change_allowed?(_new, _old), do: false

  @spec prepend_parameter_sets(t(), [binary()]) :: t()
  defp prepend_parameter_sets(engine, parameter_sets),
    do: %{engine | pending_parameter_sets: engine.pending_parameter_sets ++ parameter_sets}

  @doc """
  Feeds a payload through the parser, returning the access units completed by it,
  interleaved with parameter set change notifications - see `t:event/0`.
  """
  @spec push(t(), binary(), NALu.timestamps()) :: {[event()], t()}
  def push(engine, payload, timestamps \\ {nil, nil}) do
    {pts, dts} = timestamps

    payload =
      engine.pending_parameter_sets
      |> Enum.map(&without_start_codes/1)
      |> Enum.reject(&(&1 == <<>>))
      |> NALuParser.prefix_nalus_payloads(engine.input_stream_structure)
      |> Utils.prepend_payload(payload)

    engine = %{
      engine
      | pending_parameter_sets: [],
        previous_buffer_timestamps: {pts || dts, dts || pts}
    }

    parse(engine, payload, timestamps, _flush? = false)
  end

  @spec without_start_codes(binary()) :: binary()
  defp without_start_codes(parameter_set) do
    case strip_start_codes(parameter_set) do
      ^parameter_set ->
        parameter_set

      stripped ->
        Membrane.Logger.warning(
          "Removed an Annex B start code from a parameter set given to the parser"
        )

        stripped
    end
  end

  @spec strip_start_codes(binary()) :: binary()
  defp strip_start_codes(<<0, 0, 0, 1, rest::binary>>), do: strip_start_codes(rest)
  defp strip_start_codes(<<0, 0, 1, rest::binary>>), do: strip_start_codes(rest)

  defp strip_start_codes(parameter_set) do
    cond do
      String.ends_with?(parameter_set, <<0, 0, 0, 1>>) ->
        strip_start_codes(binary_part(parameter_set, 0, byte_size(parameter_set) - 4))

      String.ends_with?(parameter_set, <<0, 0, 1>>) ->
        strip_start_codes(binary_part(parameter_set, 0, byte_size(parameter_set) - 3))

      true ->
        parameter_set
    end
  end

  @doc """
  Drains all buffered data into access units. To be used on an input alignment change
  or end of stream.
  """
  @spec flush(t()) :: {[event()], t()}
  def flush(engine) do
    parse(engine, <<>>, engine.previous_buffer_timestamps || {nil, nil}, _flush? = true)
  end

  @spec parse(t(), binary(), NALu.timestamps(), boolean()) :: {[event()], t()}
  defp parse(engine, payload, timestamps, flush?) do
    {nalus_payloads, nalu_splitter} =
      NALuSplitter.split(
        payload,
        flush? or engine.input_alignment != :bytestream,
        engine.nalu_splitter
      )

    {nalus, nalu_parser} =
      NALuParser.parse_nalus(
        engine.nalu_parser_mod,
        nalus_payloads,
        timestamps,
        engine.nalu_parser
      )

    {access_units, au_splitter} =
      AUSplitter.split(
        engine.au_splitter_mod,
        nalus,
        flush? or engine.input_alignment == :au,
        engine.au_splitter
      )

    access_units = Enum.map(access_units, &reject_unparsable_nalus(engine, &1))

    engine = %{
      engine
      | nalu_splitter: nalu_splitter,
        nalu_parser: nalu_parser,
        au_splitter: au_splitter
    }

    {access_units, engine} = maybe_generate_timestamps(access_units, flush?, engine)

    {events, parameter_set_cache} =
      Enum.flat_map_reduce(access_units, engine.parameter_set_cache, fn {nalus, timestamps},
                                                                        cache ->
        updated_cache = ParameterSetCache.put(cache, nalus)

        au_events =
          if decodable?(engine, nalus),
            do: [{:access_unit, build_access_unit(engine, nalus, timestamps, updated_cache)}],
            else: []

        if updated_cache == cache do
          {au_events, cache}
        else
          parameter_sets = %{
            output_raw_stream_structure: output_raw_stream_structure(engine, updated_cache),
            active: updated_cache
          }

          {[{:parameter_sets, parameter_sets} | au_events], updated_cache}
        end
      end)

    {events, %{engine | parameter_set_cache: parameter_set_cache}}
  end

  @spec reject_unparsable_nalus(t(), AUSplitter.access_unit()) :: AUSplitter.access_unit()
  defp reject_unparsable_nalus(engine, nalus) do
    Enum.reject(nalus, fn nalu ->
      reject? =
        nalu.status == :error and
          (ParameterSetCache.parameter_set?(nalu) or engine.damaged_slice_policy == :drop_nalu)

      if reject? do
        Membrane.Logger.debug(
          "Ignoring a #{nalu.type} NALu that cannot be parsed: #{inspect(nalu.payload)}"
        )
      end

      reject?
    end)
  end

  @spec decodable?(t(), AUSplitter.access_unit()) :: boolean()
  defp decodable?(engine, nalus) do
    cond do
      Enum.any?(nalus, &(&1.status == :error)) ->
        Membrane.Logger.warning("Dropping an access unit containing NALus that failed to parse")
        false

      engine.nalu_parser_mod.get_first_vcl_nalu(nalus) == nil ->
        Membrane.Logger.debug("Dropping an access unit without a VCL NALu")
        false

      true ->
        true
    end
  end

  @spec output_raw_stream_structure(t(), [NALu.t()]) :: raw_stream_structure()
  defp output_raw_stream_structure(%{output_stream_structure: :annexb}, _parameter_sets),
    do: :annexb

  defp output_raw_stream_structure(engine, parameter_sets) do
    {codec_tag, _nalu_length_size} = engine.output_stream_structure
    {codec_tag, dcr_module(engine.codec).generate(parameter_sets, engine.output_stream_structure)}
  end

  @spec build_access_unit(t(), AUSplitter.access_unit(), NALu.timestamps(), [NALu.t()]) ::
          AccessUnit.t()
  defp build_access_unit(engine, nalus, timestamps, active_parameter_sets) do
    keyframe? = keyframe?(engine.codec, nalus)
    nalus = finalize_access_unit_nalus(engine, nalus, keyframe?, active_parameter_sets)

    %AccessUnit{
      nalus: nalus,
      nalus_payloads:
        Enum.map(nalus, &NALuParser.get_prefixed_nalu_payload(&1, engine.output_stream_structure)),
      timestamps: timestamps,
      keyframe?: keyframe?
    }
  end

  @spec finalize_access_unit_nalus(t(), AUSplitter.access_unit(), boolean(), [NALu.t()]) ::
          AUSplitter.access_unit()
  defp finalize_access_unit_nalus(engine, nalus, keyframe?, active_parameter_sets) do
    nalus = ParameterSetCache.reject_inactive(active_parameter_sets, nalus)

    cond do
      strip_parameter_sets?(engine) ->
        Enum.reject(nalus, &ParameterSetCache.parameter_set?/1)

      keyframe? ->
        nalus = if engine.repeat_parameter_sets, do: active_parameter_sets ++ nalus, else: nalus
        Enum.uniq_by(nalus, & &1.payload)

      true ->
        nalus
    end
  end

  defp strip_parameter_sets?(%{output_stream_structure: :annexb}), do: false

  defp strip_parameter_sets?(engine) do
    {codec_tag, _nalu_length_size} = engine.output_stream_structure
    codec_tag in out_of_band_parameter_sets_codec_tags(engine.codec)
  end

  defp out_of_band_parameter_sets_codec_tags(:h264), do: [:avc1]
  defp out_of_band_parameter_sets_codec_tags(:h265), do: [:hvc1]

  @spec maybe_generate_timestamps([AUSplitter.access_unit()], boolean(), t()) ::
          {[{AUSplitter.access_unit(), NALu.timestamps()}], t()}
  defp maybe_generate_timestamps(aus, flush?, engine) do
    {timestamped_aus, generator} =
      AUTimestampGenerator.generate_timestamps(
        engine.au_timestamp_generator_mod,
        aus,
        [flush?: flush?, input_alignment: engine.input_alignment],
        engine.au_timestamp_generator
      )

    timestamped_aus = Enum.map(timestamped_aus, fn {au, pts, dts} -> {au, {pts, dts}} end)
    {timestamped_aus, %{engine | au_timestamp_generator: generator}}
  end
end
