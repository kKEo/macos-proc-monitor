# Everyday use

| Question | Command |
|---|---|
| Is anything wrong right now? | `pmon status` |
| Why was it slow just now, or at 14:32? | `pmon why`, `pmon why --at 14:32` |
| What slowdowns were there this week? | `pmon episodes --since 7d` |
| Which apps cause the most trouble? | `pmon top --since 7d` |
| Is anything leaking, spinning or filling the disk? | `pmon findings` |
| How full is the disk, and what takes the space? | `pmon disk`, `pmon disk --scan` |
| What has one app been doing? | `pmon app Safari` |
| Give me the whole picture | `pmon report --since 7d --open` |
| Get the data into another tool | `pmon export episodes --format csv` |

`status`, `why`, `episodes`, `top` and `findings` accept `--json`.

By default, `episodes`, `top` and `report` leave out slowdowns that happened while nobody was at the Mac (screen locked, display off, or no input for two minutes). Add `--all` to include them.

How to read the output, and what "confidence" means: [Reading the output](READING-REPORTS.md). Every setting: [Configuration](CONFIGURATION.md).

## The dashboard

The menu-bar item (`pmon menu install`) opens one window with seven tabs. Every menu entry opens the same window, on the matching tab:

| Tab | What it shows | Menu entry |
|---|---|---|
| Overview | Headline numbers and history for 1 hour to 30 days: sluggishness, CPU, memory, disk, GPU, the applications that caused slowdowns, background cost | Open dashboard… (⌘D) |
| Live | The last 5 to 60 minutes, sample by sample, refreshed every 5 seconds: the index and what drives it, CPU, memory, disk, network, and the applications busy right now | Live charts… (⌘L), or click the index line |
| Slowdowns | Every recorded slowdown; select one for the explanation, the minutes around it, who caused it and any captured evidence | Explain the latest slowdown… (⌘E), Slowdowns…, or click a "Last slowdown" line |
| Findings | Leaks, runaway processes, wakeup storms, heavy writers; select one for its evidence and the application's memory and CPU over that period | Findings… (⌘F) |
| Apps | Applications by CPU used; select one for its CPU, memory and disk over time, the slowdowns it took part in and its findings | Applications… |
| Storage | Free space, its trend and when the disk will be full; after a scan, what takes the space as a map you can click into, where space can be freed, and the largest files. See [Disk space](#disk-space) | Storage… |
| Report | The whole picture on one page, as `pmon report` writes it: headline numbers, sluggishness over time, the applications that caused slowdowns, every slowdown with its main cause, findings including resolved ones, background cost. 7 days unless you pick another period; **Export** saves it as a PDF or as the HTML page | Report (last 7 days)… (⌘R) |

Most things can be drilled into: click a shaded slowdown on a chart, an application in a ranking or table, or a finding in an application's page. Closing the window leaves the menu-bar item running.

![The dashboard's Overview tab](images/dashboard-overview.png)

`pmon-menu --dashboard live` opens the window at launch; the tab can also be `storage`, `report`, `episode:<id>`, `finding:<id>` or `app:<name>`. `pmon-menu --report-pdf <file>` writes the Report tab for the last 7 days as a PDF and exits, without opening a window.

## Disk space

pmon answers three questions about the disk: how much is free and how fast that changes, what takes the space, and where some can be freed.

**Free space and trend.** The daemon records free space once a minute and keeps an hourly value for about 13 months. `pmon disk` and the Storage tab show the current figure, the space macOS can purge by itself, and a forecast from the last seven days ("full in about 4 days"). The forecast needs a day of samples. Two findings watch it for you: *Disk nearly full* and *Disk filling up*.

**What takes the space.** This needs a scan, which runs only when you ask for it: the **Scan** button in the Storage tab, or `pmon disk --scan`. It sizes every folder in your home folder and takes about a minute. It reads sizes and dates only; nothing is opened, changed or deleted. The result is kept, so the tab and `pmon disk` show it at once next time, with its age.

In the Storage tab the result is a map: each block is a folder or file, its area is its size, and large folders show what is inside them. Click a folder to look inside, use the path above the map to go back, and right-click any block for **Show in Finder**. The list next to the map holds the same entries. Colour is the kind of data (documents, developer, caches, application data and so on), the same as in the bar for the whole disk.

**Where to free space.** The scan checks the usual places and lists those that hold 100 MB or more:

| Group | What is in it |
|---|---|
| Regenerated when needed | Application caches, Xcode build data, package manager caches (npm, Gradle, Cargo, Maven and others), logs, and build output (`node_modules`, `target`, `.build`, virtual environments) of projects not built for 90 days |
| Review first | Trash, downloads older than 90 days, Xcode archives, simulator devices, iPhone backups, the virtual disks of Docker and Podman, and files of 1 GB or more unchanged for 180 days |

Each entry says what it is and what happens when it is removed. **pmon never deletes anything**: it shows the place, and you decide in Finder or with the tool's own command.

| Command | What it does |
|---|---|
| `pmon disk` | Free space, trend, and the last scan: largest folders, cleanup spots, largest files |
| `pmon disk --scan` | Scan the configured folder now (the home folder unless `storage.scanRoot` says otherwise) and keep the result |
| `pmon disk --path ~/Work` | Scan another folder once; the kept result is not replaced |
| `pmon disk --path /` | Scan the whole data volume once (everything except macOS itself), about a minute or two. To make that the kept scan, set `storage.scanRoot` to `/` |
| `pmon disk --json` | Everything, including the folder tree, as JSON |

Sizes are what the files occupy on disk, as `du` counts them, in decimal units as Finder shows them. Folders macOS does not let pmon read count as zero and are listed; see [Troubleshooting](troubleshooting.md). The part of the used space the scan does not explain (macOS itself, other users, snapshots, unreadable folders) is shown as "Outside the scan".
