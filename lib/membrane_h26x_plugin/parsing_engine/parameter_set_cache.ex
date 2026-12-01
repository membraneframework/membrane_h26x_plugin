defmodule Membrane.H26x.ParsingEngine.ParameterSetCache do
  @moduledoc false

  # Remembers the parameter sets (VPS/SPS/PPS) seen in the stream and decides
  # which of them go into an access unit.
  #
  # There is one entry per type and id. When a parameter set shows up again
  # under an id we already have, the new one replaces the old one. We keep
  # them sorted as VPS, SPS, PPS, so that a parameter set never comes before
  # the one it refers to.
  #
  # `take/2` returns the parameter sets for the next output access unit.
  # Normally these are just the ones that arrived since the last call. With
  # `repeat_parameter_sets` passed to `new/2`, a keyframe gets all of them.
  # If the output stream structure carries the parameter sets out-of-band,
  # we return nothing.

  alias Membrane.H26x.{NALu, ParsingEngine}

  @parameter_set_types [:vps, :sps, :pps]

  @enforce_keys [:repeat_parameter_sets, :out_of_band?]
  defstruct @enforce_keys ++ [active_sets: [], pending_sets: []]

  @type t :: %__MODULE__{
          repeat_parameter_sets: boolean(),
          out_of_band?: boolean(),
          active_sets: [NALu.t()],
          pending_sets: [NALu.t()]
        }

  @spec new(boolean(), ParsingEngine.stream_structure()) :: t()
  def new(repeat_parameter_sets, output_stream_structure) do
    %__MODULE__{
      repeat_parameter_sets: repeat_parameter_sets,
      out_of_band?: out_of_band?(output_stream_structure)
    }
  end

  @spec parameter_set?(NALu.t()) :: boolean()
  def parameter_set?(nalu) do
    nalu.type in @parameter_set_types
  end

  @spec put(t(), [NALu.t()]) :: t()
  def put(cache, nalus) do
    nalus
    |> Enum.filter(&parameter_set?/1)
    |> Enum.reduce(cache, fn new_ps, cache ->
      %{
        cache
        | active_sets: upsert(cache.active_sets, new_ps),
          pending_sets: upsert(cache.pending_sets, new_ps)
      }
    end)
  end

  @spec take(t(), keyframe? :: boolean()) :: {[NALu.t()], t()}
  def take(cache, keyframe?) do
    parameter_sets =
      cond do
        cache.out_of_band? -> []
        cache.repeat_parameter_sets and keyframe? -> cache.active_sets
        true -> cache.pending_sets
      end

    {parameter_sets, %{cache | pending_sets: []}}
  end

  defp out_of_band?(:annexb) do
    false
  end

  defp out_of_band?({codec_tag, _nalu_length_size}) do
    codec_tag in [:avc1, :hvc1]
  end

  defp upsert(parameter_sets, new_ps) do
    case Enum.find_index(parameter_sets, &(parameter_set_id(&1) == parameter_set_id(new_ps))) do
      nil -> Enum.sort_by(parameter_sets ++ [new_ps], &type_order/1)
      index -> List.replace_at(parameter_sets, index, new_ps)
    end
  end

  defp type_order(nalu) do
    Enum.find_index(@parameter_set_types, &(&1 == nalu.type))
  end

  defp parameter_set_id(%NALu{type: type, parsed_fields: fields}) do
    case type do
      :vps -> {:vps, fields.video_parameter_set_id}
      :sps -> {:sps, fields.seq_parameter_set_id}
      :pps -> {:pps, fields.pic_parameter_set_id}
    end
  end
end
