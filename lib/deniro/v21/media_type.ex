defmodule Deniro.V21.MediaType do
  @moduledoc false
  # Section 1.6.8, and the variants that servers send.

  @taxii "application/taxii+json;version=2.1"

  @doc "The media type of requests, and of the responses they accept."
  @spec taxii() :: String.t()
  def taxii, do: @taxii

  @spec check(String.t() | nil) ::
          :ok | {:error, :unsupported_taxii_version | :unexpected_media_type}
  def check(nil), do: {:error, :unexpected_media_type}

  def check(content_type) do
    content_type |> String.downcase() |> String.replace([" ", "\t", "\""], "") |> classify()
  end

  defp classify("application/taxii+json" <> params), do: check_version(params)
  defp classify("application/stix+json" <> params), do: check_version(params)
  defp classify("application/json" <> params), do: check_version(params)
  defp classify("application/vnd.oasis." <> _rest), do: {:error, :unsupported_taxii_version}
  defp classify(_content_type), do: {:error, :unexpected_media_type}

  defp check_version(""), do: :ok
  defp check_version(";version=2.1"), do: :ok
  defp check_version(";version=2.1;" <> params), do: check_version(";" <> params)
  defp check_version(";version=" <> _version), do: {:error, :unsupported_taxii_version}

  defp check_version(";" <> params) do
    case String.split(params, ";", parts: 2) do
      [_param, params] -> check_version(";" <> params)
      [_param] -> :ok
    end
  end

  defp check_version(_rest), do: {:error, :unexpected_media_type}
end
