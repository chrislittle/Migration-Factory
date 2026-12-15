# Contributing

## Report a problem

Open an issue, and use the bug report form or the feature request form.

An AI agent reads each new issue and adds a label. It can reply one time. It replies when the issue
needs more facts, when a page of the manual answers the question, when another issue reports the
same problem, or when the issue tells about a security problem. The agent cannot change code, and
it cannot close an issue. A maintainer reads every issue and replies on the issue. The reply of the agent does not replace that reply.

Do not open a public issue for a security problem. [SECURITY.md](SECURITY.md) tells you how
to report one privately.

## Pull requests

This repository does not accept pull requests from outside contributors yet. Open an issue
instead. The maintainer makes each change, and the change arrives here with the next release.

## Checks

Every change passes every check before a release. Run them with:

```powershell
./tools/Invoke-VmfTests.ps1
```

The checks need PowerShell 7, Pester 5.9.2, PSScriptAnalyzer 1.25.0, Node.js and the Bicep CLI.
They do not sign in to Azure.