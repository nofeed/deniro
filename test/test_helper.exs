# PROPERTY_RUNS raises the runs of each property, for CI or nightly runs.
if runs = System.get_env("PROPERTY_RUNS"),
  do: Application.put_env(:stream_data, :max_runs, String.to_integer(runs))

ExUnit.start(exclude: [:integration, :external])
