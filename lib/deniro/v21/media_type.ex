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

  def check(content_type), do: content_type |> normalize() |> classify()

  @doc """
  Whether a media type of the `versions` of an API root is TAXII 2.1, with its parameters
  and case matched as `check/1` matches them.
  """
  @spec taxii_2_1?(term()) :: boolean()
  def taxii_2_1?(media_type) when is_binary(media_type) do
    case normalize(media_type) do
      "application/taxii+json" <> params ->
        check_version(params) == :ok and versions(params) != []

      _other ->
        false
    end
  end

  def taxii_2_1?(_media_type), do: false

  defp normalize(media_type),
    do: media_type |> String.downcase() |> String.replace([" ", "\t", "\""], "")

  defp classify("application/taxii+json" <> params), do: check_version(params)
  defp classify("application/stix+json" <> params), do: check_version(params)
  defp classify("application/json" <> params), do: check_version(params)
  defp classify("application/vnd.oasis." <> _rest), do: {:error, :unsupported_taxii_version}
  defp classify(_content_type), do: {:error, :unexpected_media_type}

  defp check_version(""), do: :ok

  defp check_version(";" <> _rest = params) do
    if Enum.all?(versions(params), &(&1 == "2.1")),
      do: :ok,
      else: {:error, :unsupported_taxii_version}
  end

  defp check_version(_rest), do: {:error, :unexpected_media_type}

  defp versions(params), do: for("version=" <> version <- String.split(params, ";"), do: version)
end
