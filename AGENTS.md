# rws-io/anfs-extensions

rws's public anfs source (README.md): the packages rws publishes. It is rws's: worked on only
by rws's spaces (rws/technical), its items in rws's document store, never another organisation's (a
space works only in its organisation's repositories: summit, anfs-kb17o). Work another
organisation needs here reaches rws as a report or a request, never as commits.

- **Layout and rules** are anfs's (anfs-io/system's AGENTS.md: packages, layering, hooks, declared
  software, "Writing a tool"); this repository follows them as anfs's own extensions do.
- **Addresses**: `rws/<name>`; a dependency on anfs's is `anfs/<name>` (or bare, resolving here
  first, then lower); nothing of anfs's may depend on a package here.
- **Public**: no secret, host, address or personal detail is ever committed: secrets are fnox
  references, a machine's values its own `*.local.env`.
- **Tests**: a package's own, `bats packages/<name>/tests </dev/null`, in a temp HOME; a tool's
  `anfs tool validate <package>`.
- **History**: split from anfs-io/stack with its history (git filter-repo, 2026-12-30, talc
  anfs-xd0jk); earlier commits name anfs's items (`Dsm-Item: anfs-...`).
