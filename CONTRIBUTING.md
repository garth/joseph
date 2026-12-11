# Contributing to Joseph

Thank you for considering a contribution. Joseph is at an early stage, so please open an issue to discuss anything larger than a small fix before you start work. The design is described in [docs/design-spec.md](docs/design-spec.md).

## Licence and the contributor licence agreement

Joseph is source-available under the [PolyForm Noncommercial 1.0.0](LICENSE.md) licence. Because the project may also be offered under commercial terms, every contributor signs a short [contributor licence agreement](CLA.md) (CLA). In it you:

- confirm that you have the right to submit your work;
- grant the maintainer a perpetual, irrevocable licence to use, modify, sublicense and relicense it, including commercially;
- keep your copyright. Everyone else receives your contribution under the project's licence.

Exceptions can be agreed case by case; ask in the issue or pull request.

### Signing

A bot checks each pull request. If you have not signed yet, it comments with instructions. To sign, reply on the pull request with:

> I have read the CLA Document and I hereby sign the CLA

You sign once; the signature covers your later pull requests. A pull request cannot be merged until all of its authors have signed.

## Making a change

```sh
mix setup        # fetch deps, create and migrate the database, build assets
mix test         # run the tests
mix precommit    # compile with warnings as errors, unlock unused deps, format, test
```

Run `mix precommit` before you open a pull request and keep each pull request to one topic.
