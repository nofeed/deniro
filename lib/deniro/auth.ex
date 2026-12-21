defmodule Deniro.Auth do
  @moduledoc false
  # Adds the credentials of a client to its requests. They are kept in functions,
  # because `inspect/1` shows everything else that a request holds.

  alias Deniro.Client

  @spec add(Req.Request.t(), Client.auth() | [Client.auth()] | nil) :: Req.Request.t()
  def add(request, auth) do
    credentials = List.wrap(auth)
    kinds = Enum.map(credentials, &kind/1)

    if kinds != Enum.uniq(kinds),
      do: invalid!("only one of each kind, and only one that sets the authorization header")

    Enum.reduce(credentials, request, &put/2)
  end

  # `:authorization` is for all that set that header.
  defp kind({:basic, user, password}) when is_binary(user) and is_binary(password),
    do: :authorization

  defp kind({:bearer, token}) when is_binary(token), do: :authorization

  defp kind({:header, name, value}) when is_binary(name) and is_binary(value),
    do: if(String.downcase(name) == "authorization", do: :authorization, else: :header)

  defp kind({:mtls, options}) when is_list(options), do: :mtls
  # The value may hold a secret, so it is not shown.
  defp kind(_auth), do: invalid!("see t:Deniro.Client.auth/0")

  defp put({:basic, user, password}, request) do
    check!(user, "Basic user")
    check!(password, "Basic password")
    if user =~ ":", do: invalid!("the Basic user contains a colon")
    Req.merge(request, auth: fn -> {:basic, "#{user}:#{password}"} end)
  end

  defp put({:bearer, token}, request) do
    check!(token, "bearer token")
    Req.merge(request, auth: fn -> {:bearer, token} end)
  end

  defp put({:header, name, value}, request) do
    # A token of RFC 9110, section 5.6.2.
    unless name =~ ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/,
      do: invalid!("the header name is not valid")

    check!(value, "header value")
    name = String.downcase(name)

    # Before the steps of the caller, which may sign the headers.
    Req.Request.prepend_request_steps(request,
      deniro_auth: &Req.Request.put_header(&1, name, value)
    )
  end

  defp put({:mtls, options}, request) do
    options = Keyword.replace_lazy(options, :password, &hide/1)

    connect_options =
      request
      |> Req.Request.get_option(:connect_options, [])
      |> Keyword.update(:transport_opts, options, &Keyword.merge(&1, options))

    Req.merge(request, connect_options: connect_options)
  end

  defp hide(password) when is_function(password), do: password
  defp hide(password), do: fn -> password end

  # Mint refuses a header with control characters, with an error that shows its value.
  defp check!(value, field) do
    cond do
      value =~ ~r/[\x00-\x08\x0A-\x1F\x7F]/ ->
        invalid!("the #{field} contains a control character")

      value =~ ~r/\A[ \t]|[ \t]\z/ ->
        invalid!("the #{field} starts or ends with whitespace")

      true ->
        :ok
    end
  end

  @spec invalid!(String.t()) :: no_return()
  defp invalid!(problem), do: raise(ArgumentError, "invalid :auth: #{problem}")
end
