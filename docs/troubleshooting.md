# Troubleshooting

| Symptom | What to check |
|---|---|
| `pmon status` says the daemon is not running | `tail ~/Library/Application\ Support/pmon/pmond.log`, then `pmon install` again. With Homebrew: `tail /opt/homebrew/var/log/pmond.log`, then `brew services restart pmon` |
| `brew install` asks for newer Command Line Tools | The release has no bottle for your Mac (an Intel Mac, or macOS older than 14, is not supported). Otherwise update them in Software Update and try again |
| `pmon status` says two LaunchAgents start the daemon | Both `pmon install` and Homebrew set it up; keep one (`pmon uninstall`, or `brew services stop pmon`) |
| "version" line in `pmon status` | The daemon and the CLI differ: run `pmon install` from the newer build |
| "update" line in `pmon status` | A newer release exists: `pmon update` installs it |
| `pmon update` fails with HTTP 403 | GitHub's limit of 60 unauthenticated API requests an hour per address was reached; try again later |
| An update started from the menu failed | The reason is in the menu and in `~/Library/Application Support/pmon/update.log` |
| System processes show "coarser data" | Normal without the helper; see above |
| A slowdown you felt was not recorded | Run `pmon mark` when it happens; marks are used to tune detection (`pmon calibrate`) |
| An episode names "Kernel and short-lived processes" | Switch on the `shortLived` collector: `pmon config set shortLived triggered` |
| Notifications do not appear | Allow notifications for "Script Editor" in System Settings › Notifications |
| The Storage tab or `pmon disk` says folders could not be read | macOS protects Mail, Messages, Safari, Photos and other apps' data. They count as zero. To include them, allow your terminal under System Settings › Privacy & Security › Full Disk Access and run `pmon disk --scan` there; the Storage tab shows the same result. Granting Full Disk Access to `pmon-menu` itself is not recommended: macOS forgets it at the next update |
| Desktop, Documents or Downloads show as "not readable" | You declined when macOS asked. Allow pmon-menu (or your terminal) under System Settings › Privacy & Security › Files and Folders, then scan again |
| The folder sizes do not add up to the used space | Normal: macOS itself, other users, local snapshots and unreadable folders are outside the scan and shown as "Outside the scan". Set `storage.scanRoot` to `/` to cover more |
| `pmon disk` shows "No trend yet" | The forecast needs a day of samples from a daemon of this version; restart the daemon after upgrading (`pmon install`, or `brew services restart pmon`) |
