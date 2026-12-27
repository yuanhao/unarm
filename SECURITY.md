# UnARM security

## Report a vulnerability

Keep suspected security issues private. Examples include unexpected access to host data, guest state leaking across runs, or a translation that bypasses a memory permission check. If you're unsure whether a bug has security implications, start privately.

### Invited preview testers

Use the one-to-one channel where the maintainer shared the preview. Ask the maintainer to confirm the recipient and agree on a private way to share details first. A group conversation, a repository issue or a pull request can expose the report to other people. If you have no confirmed channel, keep the details offline.

### GitHub reports

1. If GitHub shows **Report a vulnerability** in this repository’s Security tab, use the [private report form](https://github.com/yuanhao/unarm/security/advisories/new). Confirm the repository is `yuanhao/unarm` and the page is a private advisory form before entering any details.
2. If the form is missing and you are comfortable identifying yourself, you can [request a private reporting channel](https://github.com/yuanhao/unarm/issues/new?template=private-contact.yml). Treat that request and your GitHub username as **public**. Keep the suggested title, check the box and send no details, links or attachments. Wait for a maintainer to confirm a private route. If you prefer to stay unidentified or neither route is available, keep the report offline.

### What to include

In the private report, include what you expected to be isolated, what you observed, the revision, the host and runtime versions, and the affected configuration. A small synthetic example or a short sequence of ARM64 instructions is enough to start. Please omit credentials, real user data, browser profiles, guest images and memory dumps. Test only with systems and data you control.

## Running programs safely

The [standalone SDK](docs/linux.md) and [debugger](docs/debugger.md) are development tools for **trusted programs**. They run a static little-endian AArch64 Linux executable with a limited set of system calls. A worker helps you stop a run. It does not make UnARM a security sandbox.

- Treat the executable, engine build and host callbacks as trusted code. Avoid running binaries from issue attachments. Build small examples from reviewed source.
- The guest can read the arguments, environment entries, standard input and virtual files you supply. Provide only what it needs. Treat output as guest-controlled text when displaying or logging it.
- Run guests in a disposable worker or process. Set instruction and output limits and enforce a timeout from outside the worker. Those limits alone cannot bound elapsed time or total host memory.
- Keep debugger checkpoints and [code cache snapshots](docs/code-cache.md) private. Checkpoints can identify predictable inputs. Snapshots contain generated Wasm that may reveal constants and addresses. Only restore trusted artifacts. Checksums detect corruption without authenticating the sender.

A full Linux integration supplies its own kernel, storage, devices and networking. Review the permissions and isolation provided by that host separately. The standalone runner's file and syscall restrictions do not apply to a full VM.
