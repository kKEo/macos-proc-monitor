# Privacy and cost

## What is recorded

- All data stays in your home directory. Nothing pmon records is ever sent anywhere.
- pmon's only network traffic is the update check: about once a day the daemon asks GitHub's API (`api.github.com`) for the latest release of pmon. The request carries no data about you or your Mac beyond what any HTTPS request does (your IP address and a `pmon/<version>` user agent). `pmon update` additionally downloads the release archive from GitHub. Switch the automatic check off with `pmon config updates off`; `pmon update` then contacts GitHub only when you run it.
- It records process names, executable paths, app names and resource counters. It does not record window titles, file names, network destinations or keystrokes.
- A disk scan (`pmon disk --scan`, the Storage tab) is the one place where file and folder names are kept: the names and sizes of your larger folders and files go into `~/Library/Application Support/pmon/disk-scan.json`, readable by you only. Scans run only when you ask for one. The file never goes into the database or into an exported report; delete it at any time, and `pmon uninstall --purge` removes it. The daemon itself records only how much space is free.
- Command-line arguments are not collected unless you switch the `args` collector on, and then only into capture files, never the database.
- Stack captures (the `stack` collector, off by default) contain function names from the sampled program.

## What it costs

In normal use the daemon takes about 0.3 % of one core and 30 MB of memory, including the `top` child process it uses to see system-owned processes. It samples less often when you are away, when the display is off, and on battery in Low Power Mode. If its own sweeps become slow it backs off by itself and records that it did.

The database stays under roughly 200 MB: raw samples are kept for 48 hours (30 days around a slowdown), per-minute summaries for 14 days, hourly ones for about 13 months, daily ones indefinitely.

A disk scan is not part of this: it runs only on request, in the program you started it from, and uses about half a core for a minute (1.5 million files in 40 seconds on the machine it was measured on).
