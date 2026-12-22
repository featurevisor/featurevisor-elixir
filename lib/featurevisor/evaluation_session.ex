defmodule Featurevisor.RequirementCycleError do
  @moduledoc false
  defexception message: "Circular dependency"
end

defmodule Featurevisor.RequirementError do
  @moduledoc false
  defexception [:message]

  @doc false
  # Runs fun, raising anything that fails in it as a RequirementError, so the
  # evaluation that reads a condition fails with reason error, even under not.
  # Cycles and requirement errors already raised pass through as they are.
  def wrap(fun) do
    fun.()
  rescue
    error in [Featurevisor.RequirementCycleError, __MODULE__] ->
      reraise error, __STACKTRACE__

    error ->
      reraise __MODULE__, [message: Exception.message(error)], __STACKTRACE__
  end
end

defmodule Featurevisor.EvaluationSession do
  @moduledoc false

  # A session belongs to one public evaluation and lives in the process dictionary of the
  # process running it, under keys holding its reference, deleted when the evaluation ends.
  # It is passed only to internal prerequisite reads. A table of its own per evaluation
  # cost about 0.6 microseconds of a 10 microsecond flag read to create and delete, and
  # copied every frame and memo value in and out.
  @parts [:active, :segments, :memo, :pending_error, :failed_frame]

  def new, do: make_ref()

  def close(session) do
    for part <- @parts, do: Process.delete({__MODULE__, session, part})
    :ok
  end

  defp get(session, part, default \\ nil), do: Process.get({__MODULE__, session, part}, default)
  defp put(session, part, value), do: Process.put({__MODULE__, session, part}, value)
  defp take(session, part), do: Process.delete({__MODULE__, session, part})

  @doc false
  # The keys the session remembers, for tests of its bounds.
  def memo_keys(session), do: Map.keys(get(session, :memo, %{}))

  def dependency_of(session) do
    case get(session, :active) do
      [parent | _] -> parent.current
      _ -> nil
    end
  end

  # The identity the modules' before_evaluation left, and, with keep_context, the context
  # they left, which observers of a failed evaluation get.
  def update_current(session, options, keep_context \\ false) do
    current = identity(options)
    [frame | ancestors] = get(session, :active)
    frame = %{frame | current: current}
    frame = if keep_context, do: Map.put(frame, :context, options.context), else: frame
    put(session, :active, [frame | ancestors])
  end

  # The frame of the evaluation that failed last in this session, once: its identity after
  # before_evaluation, `current`, and the context kept with it, if any.
  def failed(session), do: take(session, :failed_frame)

  def bypass_memo(session) do
    [frame | ancestors] = get(session, :active)
    put(session, :active, [%{frame | memoable: false} | ancestors])
  end

  # Runs fun in a frame of its own, or answers from the session's memo. With observe, fun
  # answers a tuple whose first element is the result, and observe gets that tuple once the
  # frame is released, before a memo step rewrites the result, and never for an answer
  # from the memo, since a session remembers its dependencies and observes each once.
  def run(session, options, prerequisite, fun, observe \\ nil) do
    identity = identity(options)

    active = get(session, :active, [])

    if Enum.any?(active, &(&1.identity == identity or &1.current == identity)),
      do: raise(Featurevisor.RequirementCycleError)

    if length(active) + segment_depth(session) > 256,
      do:
        raise(Featurevisor.RequirementCycleError, message: "Evaluation dependency depth exceeded")

    # The frame above is the one `active` already holds, so it is not read again.
    requester =
      case active do
        [parent | _] -> parent.current
        _ -> nil
      end

    key = if prerequisite, do: memo_key(identity, requester, options), else: nil

    remembered = if key, do: recall(session, key, options[:context]), else: :error

    if remembered != :error do
      elem(remembered, 1)
    else
      put(session, :active, [%{identity: identity, current: identity, memoable: true} | active])

      computed =
        try do
          options =
            if prerequisite,
              do:
                options
                |> Map.put(:dependency_of, requester)
                |> Map.put(:dependency_purpose, options[:dependency_purpose] || :condition),
              else: options

          options =
            if is_nil(options[:dependency_purpose]),
              do: Map.delete(options, :dependency_purpose),
              else: options

          answer = fun.(options)
          result = if observe, do: elem(answer, 0), else: answer
          result = if prerequisite, do: normalize_getter(result, options), else: result

          # The context is the term the read began with, so only what a callback could have
          # changed meanwhile, the state and the child, is read again.
          if key do
            [frame | _] = get(session, :active)

            if frame.memoable && key === memo_key(identity, requester, options) do
              if minimal = minimal(result, options[:dependency_purpose]),
                do: put_memo(session, key, options[:context], minimal)
            end
          end

          if observe, do: {result, answer}, else: result
        rescue
          error ->
            [frame | _] = get(session, :active)
            put(session, :pending_error, {identity, requester, if(frame.memoable, do: key)})
            put(session, :failed_frame, frame)

            reraise error, __STACKTRACE__
        after
          put(session, :active, active)
        end

      if observe do
        {result, observation} = computed
        observe.(observation)
        result
      else
        computed
      end
    end
  end

  def remember(session, options, result, true) do
    identity = identity(options)
    pending = take(session, :pending_error)
    requester = dependency_of(session)
    key = memo_key(identity, requester, options)

    if pending === {identity, requester, key} do
      if minimal = minimal(result, options[:dependency_purpose]),
        do: put_memo(session, key, options[:context], minimal)
    end

    :ok
  end

  def remember(_session, _options, _result, _prerequisite), do: :ok

  # What the session remembers for a key, when read in the context it was evaluated in. BEAM
  # values never change, so the context of a dependency read is most often the very term the
  # last read of that dependency had, which compares at once, and a context that is only
  # equal compares in C without copying, however large. A read in another context forgets the
  # last, which costs at most one more evaluation, never a wrong answer. From OTP 27, exact
  # equality tells -0.0 from 0.0. Before it they are one value to every comparison the SDK
  # makes, and bucketing writes both as 0.
  defp recall(session, key, context) do
    case get(session, :memo, %{}) do
      %{^key => {remembered, value}} when remembered === context -> {:ok, value}
      _ -> :error
    end
  end

  # BEAM values are immutable, so the memo keeps every value on this request's heap as it is,
  # and the context it was evaluated in by reference.
  defp put_memo(session, key, context, value),
    do: put(session, :memo, Map.put(get(session, :memo, %{}), key, {context, value}))

  defp identity(options) do
    %{type: options.type}
    |> maybe_put(:feature_key, options[:feature_key])
    |> maybe_put(:variable_key, options[:variable_key])
    # A package's entry, such as a schema, is the requester of the leaves its conditions read.
    |> maybe_put(:key, options[:entry_key])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Everything a dependency's answer follows but the context, which recall compares, so a
  # context of any term keeps the memo and costs a read nothing to key. Encoding the context
  # into the key, as before, walked the whole context twice a read: about 3 ms for a context
  # holding a map of 4,000 entries.
  defp memo_key(identity, requester, options) do
    sticky =
      if options[:sticky_owner] == true,
        do:
          {options[:sticky_features_token] || :owner, options[:sticky_variables_token] || :owner},
        else: {options[:sticky_features], options[:sticky_variables]}

    {identity, requester, options[:dependency_purpose] || :condition, sticky,
     options[:regex_cache], options[:state_signature] && options[:state_signature].(),
     options[:child_signature] && options[:child_signature].()}
  end

  def segment(session, key, fun) do
    active = get(session, :segments, [])
    frames = length(get(session, :active, []))

    if key in active, do: raise(Featurevisor.RequirementCycleError)

    if frames + length(active) > 256,
      do:
        raise(Featurevisor.RequirementCycleError, message: "Evaluation dependency depth exceeded")

    put(session, :segments, [key | active])

    try do
      fun.()
    after
      put(session, :segments, active)
    end
  end

  defp segment_depth(session), do: length(get(session, :segments, []))

  defp minimal(%Featurevisor.Evaluation{} = evaluation, :composition),
    do: minimal_json(evaluation)

  defp minimal(%Featurevisor.Evaluation{} = evaluation, _purpose) do
    if not safe_json?(evaluation.variable_value) or
         not safe_json?(evaluation.variation_value) or
         not safe_json?(evaluation.variation),
       do: nil,
       else: minimal_json(evaluation)
  end

  defp minimal(_, _), do: nil

  defp normalize_getter(%Featurevisor.Evaluation{type: :variable} = evaluation, options) do
    # Whether a condition's read has no value, worked out while the definitions are
    # whole, before the memo keeps a smaller copy. A composition holds null instead.
    no_value =
      if options[:dependency_purpose] != :composition,
        do: Featurevisor.Evaluation.no_value?(evaluation)

    schema = evaluation.variable_schema || evaluation.variable || %{}
    value = evaluation.variable_value

    value =
      if is_nil(schema["compose"]) and schema["type"] == "json" and is_binary(value) do
        case Jason.decode(value) do
          {:ok, decoded} ->
            decoded

          {:error, error} ->
            options.report.(%{
              level: :error,
              code: "evaluation_error",
              message: "getVariable failed",
              originalError: error,
              details: %{featureKey: evaluation.feature_key, variableKey: evaluation.variable_key}
            })

            nil
        end
      else
        value
      end

    %{evaluation | variable_value: value, __getter_value_normalized: true, __no_value: no_value}
  end

  defp normalize_getter(evaluation, _options), do: evaluation

  defp minimal_json(evaluation) do
    %Featurevisor.Evaluation{
      type: evaluation.type,
      key: evaluation.key,
      feature_key: evaluation.feature_key,
      variable_key: evaluation.variable_key,
      reason: evaluation.reason,
      enabled: evaluation.enabled,
      variation_value: evaluation.variation_value,
      variation: if(evaluation.variation, do: Map.take(evaluation.variation, ["value"])),
      variable_value: evaluation.variable_value,
      __getter_value_normalized: evaluation.__getter_value_normalized,
      __no_value: evaluation.__no_value,
      variable_schema:
        if(evaluation.variable_schema, do: Map.take(evaluation.variable_schema, ["type"])),
      variable: if(evaluation.variable, do: Map.take(evaluation.variable, ["type", "compose"]))
    }
  end

  defp safe_json?(_value, depth) when depth > 64, do: false

  defp safe_json?(value, _depth)
       when is_nil(value) or is_boolean(value) or is_binary(value) or is_integer(value), do: true

  defp safe_json?(value, _depth) when is_float(value),
    do: abs(value) < 1.797_693_134_862_315_7e308

  defp safe_json?(value, depth) when is_list(value),
    do: Enum.all?(value, &safe_json?(&1, depth + 1))

  defp safe_json?(value, depth) when is_map(value) do
    not is_struct(value) and
      Enum.all?(value, fn {key, item} ->
        (is_binary(key) or is_atom(key)) and safe_json?(item, depth + 1)
      end)
  end

  defp safe_json?(_value, _depth), do: false
  defp safe_json?(value), do: safe_json?(value, 0)
end
