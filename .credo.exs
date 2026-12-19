%{
  configs: [
    %{
      name: "default",
      checks: %{extra: [{Credo.Check.Design.DuplicatedCode, []}]}
    }
  ]
}
