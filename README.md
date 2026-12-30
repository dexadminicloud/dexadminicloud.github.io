# dexadminicloud.github.io

GitHub Pages user site that provides the short launcher command for the 1E Tachyon PowerShell Toolkit:

```powershell
irm dexadminicloud.github.io/1epstoolkit | iex
```

Works in Windows PowerShell 5.1 and PowerShell 7. The launcher itself lives in
[dexadminicloud/ps1etoolkit-launcher](https://github.com/dexadminicloud/ps1etoolkit-launcher).

## How it works

`1epstoolkit/index.html` is not HTML. It is a short PowerShell stub (ASCII, no BOM) that runs the pinned launcher:

```powershell
irm 'https://raw.githubusercontent.com/dexadminicloud/ps1etoolkit-launcher/v1.2.34/bootstrap.ps1' | iex
```

Pages handles the user's command like this:

| Request | Pages response |
|---|---|
| `irm dexadminicloud.github.io/1epstoolkit` | PowerShell adds `http://` when the scheme is missing |
| `http://dexadminicloud.github.io/1epstoolkit` | `301` to `https://...` |
| `https://dexadminicloud.github.io/1epstoolkit` | `301` to `.../1epstoolkit/` (it's a folder) |
| `https://dexadminicloud.github.io/1epstoolkit/` | `200`, `index.html` served as `text/html; charset=utf-8` |

`Invoke-RestMethod` follows both redirects and returns the body as a plain string in 5.1 and 7, and `iex` runs it.

Why a folder with `index.html`, not an extensionless file:
- A file with no extension is served as `application/octet-stream`. Today that also comes back as a string, but it depends on how each PowerShell version treats binary content types.
- The folder layout gives `text/html; charset=utf-8`, the same as any normal page. It was verified live against an existing github.io folder site (`irm mozilla.github.io/pdf.js`) in both PowerShell versions.

`.nojekyll` makes Pages serve files as they are, with no Jekyll processing. `.gitattributes` (`* -text`) stops git from converting line endings.

## Publish (first time or after a change)

On a machine with `git` and `gh`, logged in to github.com (`gh auth login`), run this from this folder:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\publish-pages.ps1
```

It does the following:
1. Checks the stub: it must be ASCII, parse as PowerShell and contain exactly one pinned raw URL, and that URL must be live (the launcher tag must already be published).
2. Commits with the Co-authored-by trailer and creates or reuses the public repo `dexadminicloud/dexadminicloud.github.io`. Then it pushes `main`.
3. Enables Pages from `main` / `(root)` with `gh api`. If Pages is already enabled, it accepts that, and it corrects a different source.
4. Waits for the build. Then it runs the exact user command `irm dexadminicloud.github.io/1epstoolkit` in 5.1 (and 7, if installed) until the result matches the committed stub. Nothing is run with `iex`.
5. Prints the one-liner.

It's safe to re-run. Options: `-WaitMinutes` (default 15) and `-SkipSmokeTest`.

The repo must be named exactly `<account>.github.io`. This works for both a user and an organisation account.

## Release a new launcher version

1. In **ps1etoolkit-launcher**: set `$Ref` in `bootstrap.ps1` to the new tag and run `.\publish.ps1 -Tag v1.2.35`.
2. **Here**: change the tag in `1epstoolkit\index.html`. This is the only place to change. Then run `.\publish-pages.ps1`.

Pages caches content for up to 10 minutes, so some users get the previous version for a short while after a release. Both versions are pinned and complete, so this is harmless.

## Test locally

```powershell
.\tests\Test-PagesStub.ps1          # offline: mock Pages server (http->https 301, folder 301, content types)
.\tests\Test-PagesStub.ps1 -Live    # also checks the published site and pinned bootstrap (download only)
```

> Don't commit tenant URLs, credentials or tokens. This repo and site are public.
