# Security

Please report vulnerabilities privately using GitHub's [Security Advisories](https://github.com/Kilbex/QuotaPier/security/advisories/new) form (**Security -> Report a vulnerability**) or by emailing Maya Bennett <iarmy0102@gmail.com>. Do not post live `~/.claude.json` files, account UUIDs, or private Codex transcripts in public issues.

## Privacy and local boundaries

- QuotaPier reads local agent files only and makes no network requests of its own (passing `--antigravity` invokes the locally installed `agy` CLI with `--print /usage` and `num_turns == 0` validation).
- Account identifiers from `~/.claude.json` are hashed (SHA-256 prefix) before entering persisted window or notice IDs.
- All file opens check regular-file status (`S_IFREG`) and bound read sizes.
