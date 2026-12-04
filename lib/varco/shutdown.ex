defmodule Varco.Shutdown do
  @moduledoc """
  Tracks graceful shutdown / connection draining state.
  """

  @key {__MODULE__, :draining}

  @spec draining?() :: boolean()
  def draining? do
    :persistent_term.get(@key, false)
  end

  @spec start_draining() :: :ok
  def start_draining do
    :persistent_term.put(@key, true)
    :ok
  end

  @spec reset() :: :ok
  def reset do
    :persistent_term.put(@key, false)
    :ok
  end
end
