defmodule Membrane.H265.Parser do
  @moduledoc """
  Membrane element providing parser for H265 encoded video stream.

  The parser:
  * prepares and sends the appropriate stream format, based on information provided in the stream and via the element's options
  * splits the incoming stream into H265 access units - each buffer being output is a `Membrane.Buffer` struct with a
  binary payload of a single access unit
  * enriches the output buffers with the metadata describing the way the access unit is split into NAL units, type of each NAL unit
  making up the access unit and the information if the access unit hold a keyframe.

  The parser handles one of three possible input alignments, depending on the structure of the input buffers:
  * `:bytestream` - each input buffer contains some part of H265 stream's payload, but not necessary a logical
  H265 unit (like NAL unit or an access unit). Can be used for i.e. for parsing the stream read from the file.
  * `:nalu` - each input buffer contains a single NAL unit's payload
  * `:au` - each input buffer contains a single access unit's payload

  The input alignment is set automatically, based on the input stream format received by that element:
  * Receiving `Membrane.RemoteStream` results in the input alignment being set to `:bytestream`
  * Receiving `%Membrane.H265{alignment: :nalu}` results in the input alignment being set to `:nalu`.
  * Receiving `%Membrane.H265{alignment: :au}` results in the input alignment being set to `:au`.

  The parser also allows for conversion between stream structures. The available structures are:
  * Annex B, `:annexb` - In a stream with this structure each NAL unit is prefixed by three or
  four-byte start code (`0x(00)000001`) that allows to identify boundaries between them.
  * hvc1, `:hvc1` - In such stream a DCR (Decoder Configuration Record) is included in `stream_format`
  and NALUs lack the start codes, but are prefixed with their length. The length of these prefixes
  is contained in the stream's DCR. PPSs, SPSs and VPSs (Picture Parameter Sets, Sequence Parameter Sets and Video Parameter Sets)
  are transported in the DCR.
  * hev1, `:hev1` - The same as hvc1, only that parameter sets may be also present in the stream (in-band).
  """

  use Membrane.Filter

  alias Membrane.{H265, RemoteStream}
  alias Membrane.H26x.Utils

  @nalu_length_size 4
  @codec :h265

  def_input_pad :input,
    flow_control: :auto,
    accepted_format: any_of(RemoteStream, H265)

  def_output_pad :output,
    flow_control: :auto,
    accepted_format:
      %H265{alignment: alignment, nalu_in_metadata?: true} when alignment in [:nalu, :au]

  def_options vpss: [
                spec: [binary()],
                default: [],
                description: """
                Video Parameter Set NAL unit binary payloads - if absent in the stream, may
                be provided via this option (only available for `:annexb` output stream format)

                Any decoder conforming to the profiles specified in "Annex A" of ITU/IEC H265 (08/21),
                but does not support INBLD may discard all VPS NAL units.
                """
              ],
              spss: [
                spec: [binary()],
                default: [],
                description: """
                Sequence Parameter Set NAL unit binary payloads - if absent in the stream, should
                be provided via this option (only available for `:annexb` output stream format).
                """
              ],
              ppss: [
                spec: [binary()],
                default: [],
                description: """
                Picture Parameter Set NAL unit binary payloads - if absent in the stream, should
                be provided via this option (only available for `:annexb` output stream format).
                """
              ],
              skip_until_keyframe: [
                spec: boolean(),
                default: true,
                description: """
                Determines whether to drop the stream until the first key frame is received.

                Defaults to true.
                """
              ],
              damaged_slice_policy: [
                spec: :drop_nalu | :drop_access_unit,
                default: :drop_nalu,
                description: """
                Determines what happens to an access unit with a slice that cannot be parsed.

                If `:drop_nalu`, only that slice is dropped and the rest of the access unit
                is sent, so a decoder may show a damaged frame.
                If `:drop_access_unit`, the whole access unit is dropped, so the frame is skipped.

                An access unit that is left with no slice is dropped in both cases.
                """
              ],
              repeat_parameter_sets: [
                spec: boolean(),
                default: false,
                description: """
                Repeat all parameter sets (`vps`, `sps` and `pps`) on each IRAP picture.

                Parameter sets may be retrieved from:
                  * The stream
                  * `Parser` options.
                  * `Decoder Configuration Record`, sent in `:hcv1` and `:hev1` stream types
                """
              ],
              output_alignment: [
                spec: :au | :nalu,
                default: :au,
                description: """
                Alignment of the buffers produced as an output of the parser.
                If set to `:au`, each output buffer will be a single access unit.
                Otherwise, if set to `:nalu`, each output buffer will be a single NAL unit.
                """
              ],
              output_stream_structure: [
                spec:
                  nil
                  | stream_structure()
                  | :hvc1
                  | :hev1,
                default: nil,
                description: """
                format of the outgoing H265 stream, if set to `:annexb` NALUs will be separated by
                a start code (0x(00)000001) or if set to `:hvc1` or `:hev1` they will be prefixed by their size.
                Additionally for `:hvc1` and `:hev1` a tuple can be passed containing the atom and
                `nalu_length_size` that determines the size in bytes of each NALU's field
                describing their length (by default 4). In hvc1 output streams the PPSs, SPSs and VPSs will be
                transported in the DCR, when in hev1 they will be present only in the stream (in-band).
                If not provided or set to nil the stream's structure will remain unchanged.
                """
              ],
              generate_best_effort_timestamps: [
                spec:
                  false
                  | %{
                      :framerate => {pos_integer(), pos_integer()},
                      optional(:add_dts_offset) => boolean()
                    },
                default: false,
                description: """
                Generates timestamps based on given `framerate`.

                This option works only when `Membrane.RemoteStream` format arrives.

                Keep in mind that the generated timestamps may be inaccurate and lead
                to video getting out of sync with other media, therefore H265 stream
                should be kept in a container that stores the timestamps alongside.

                PTS are derived from each frame's presentation order, recovered by
                sorting the access units by their Picture Order Count (POC). Because
                PTS are based on the relative POC order rather than the absolute POC
                values, the timestamps stay correct even when POC values are not
                continuous within a Coded Video Sequence (e.g. when a sub-bitstream is
                produced by dropping a higher temporal sub-layer).

                Recovering the presentation order requires buffering (reordering) a
                bounded number of access units before emitting them, which introduces
                a constant latency of that many frame durations. The buffer depth is
                taken from the SPS `sps_max_num_reorder_pics`, so the latency is as low
                as the stream allows; when the stream can't reorder frames (that value
                being 0) the buffering is disabled and no latency is added.

                By default, the parser adds negative DTS offset to the timestamps,
                so that in case of frame reorder (which always happens when B frames
                are present) the DTS is always bigger than PTS. If that is not desired,
                you can set `add_dts_offset: false`.
                """
              ],
              infer_dts_from_pts: [
                spec: boolean(),
                default: false,
                description: """
                Infers missing DTS from PTS and the Picture Order Count, for streams that
                carry only PTS (e.g. RTP). The stream must start with a random-access picture.
                Cannot be combined with `generate_best_effort_timestamps`.
                """
              ]

  @typedoc """
  Format of the H265 stream, if set to `:annexb` NALUs will be separated by
  a start code (0x(00)000001) or if set to `:hvc1` or `:hev1` they will be
  prefixed by their size.
  """
  @type stream_structure ::
          :annexb | {codec_tag :: :hvc1 | :hev1, nalu_length_size :: pos_integer()}

  @impl true
  def handle_init(_ctx, opts) do
    output_stream_structure =
      case opts.output_stream_structure do
        :hvc1 -> {:hvc1, @nalu_length_size}
        :hev1 -> {:hev1, @nalu_length_size}
        stream_structure -> stream_structure
      end

    state =
      Utils.init_state(@codec,
        output_stream_structure: output_stream_structure,
        generate_best_effort_timestamps: opts.generate_best_effort_timestamps,
        infer_dts_from_pts: opts.infer_dts_from_pts,
        output_alignment: opts.output_alignment,
        skip_until_keyframe: opts.skip_until_keyframe,
        repeat_parameter_sets: opts.repeat_parameter_sets,
        damaged_slice_policy: opts.damaged_slice_policy,
        initial_parameter_sets: opts.vpss ++ opts.spss ++ opts.ppss
      )

    {[], state}
  end

  @impl true
  def handle_stream_format(:input, stream_format, ctx, state) do
    input = parse_raw_input_stream_structure(stream_format)
    Utils.handle_stream_format(input, Map.get(stream_format, :framerate), ctx, state)
  end

  @impl true
  def handle_buffer(:input, %Membrane.Buffer{} = buffer, ctx, state),
    do: Utils.handle_buffer(buffer, ctx, state)

  @impl true
  def handle_end_of_stream(:input, ctx, state) when ctx.pads.input.start_of_stream?,
    do: Utils.handle_end_of_stream(ctx, state)

  @impl true
  def handle_end_of_stream(_pad, _ctx, state) do
    {[end_of_stream: :output], state}
  end

  defp parse_raw_input_stream_structure(%RemoteStream{}), do: {:bytestream, :annexb}

  defp parse_raw_input_stream_structure(%H265{
         alignment: alignment,
         stream_structure: stream_structure
       }),
       do: {alignment, stream_structure}
end
