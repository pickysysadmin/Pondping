# Contributing to Pondping

Thanks for your interest in Pondping. Bug reports, fixes and improvements are welcome.

## Bugs and ideas

Open an issue at
[github.com/pickysysadmin/Pondping/issues](https://github.com/pickysysadmin/Pondping/issues).
The bug report form asks for the app version and build (shown in Settings), your device
and OS version, and your ntfy server version. If you'd rather not use GitHub, email
`eric@pickysysadmin.ca` with the same details.

Problems with the push relay itself belong in
[Pondping-Relay](https://github.com/pickysysadmin/Pondping-Relay/issues). If you're not
sure which one it is, open the issue here.

## Pull requests

Pull requests are welcome on GitHub. For anything bigger than a small fix, please open an
issue first so we can agree on the approach before you put time into it.

The GitHub repository is a mirror. Accepted changes are merged into the main repository
and then pushed back to GitHub, which marks the pull request as merged. Your commits
keep your name. Issue numbers in the code, docs and commit messages (`#17`) come from the
main repository's private tracker, not from GitHub.

Before sending a pull request, run `scripts/run-tests.sh unit`. It must pass, and the
build must have no warnings.

Security problems are the exception: please report them privately, as described in
[SECURITY.md](SECURITY.md), and don't open a public issue.

## Licensing of contributions

Pondping is licensed under the GNU General Public License, version 3 or (at your option)
any later version (see [LICENSE](LICENSE)). Pondping is also published on Apple's App
Store, whose terms add restrictions the GPL doesn't allow. As the copyright holder of the
existing code, the maintainer can publish it there anyway, but that only covers code the
maintainer owns. So contributions come with one extra permission.

By submitting a contribution to this project (a pull request, patch, or any other code,
documentation or assets), you agree that:

1. Your contribution is licensed under the GNU General Public License, version 3 or (at
   your option) any later version, the same as the rest of Pondping.
2. You grant Eric Schewe, the maintainer, a perpetual, worldwide, non-exclusive,
   royalty-free and irrevocable permission to distribute your contribution, as part of
   Pondping or a work based on it, through Apple's App Store, TestFlight and other app
   distribution platforms, even where those platforms' terms add restrictions beyond the
   GPL.
3. You have the right to submit the contribution under these terms. If it includes work
   by anyone else, that work is under a license compatible with GPL version 3, and
   you've said where it came from.

You keep the copyright in your contribution. This permission covers only distribution
through app stores, and only the maintainer receives it. Everyone else gets your
contribution under the GPL alone.

## Name and icon

The GPL covers the source code. It doesn't give permission to use the Pondping name,
logo or app icons. If you publish a fork, please give it a different name and icon so
nobody mistakes it for the original app.
