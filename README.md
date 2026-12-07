# pg-node-auto-restart

Restart the PasarGuard node (`pg-node`) once a night at a random moment between **04:00 and 06:00 Tehran time**. systemd draws a new random moment every night, so your nodes don't all restart at once, and no two nodes keep restarting together.

Each restart is what you would run by hand:

```bash
docker compose -f /opt/pg-node/docker-compose.yml down --remove-orphans
docker compose -f /opt/pg-node/docker-compose.yml up -d
```

## One-click install

As root:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xmohammad1/pg-node-auto-restart/main/pg-node-auto-restart.sh) install
```

As a normal user with sudo:

```bash
curl -fsSL https://raw.githubusercontent.com/xmohammad1/pg-node-auto-restart/main/pg-node-auto-restart.sh | sudo bash -s -- install
```

`sudo bash <(curl ...)` does not work, because sudo closes the `/dev/fd/63` pipe before bash can read it. Use the second form.

To give the node its own slot (see [Random or slot](#random-or-slot)), add `--slot K/N`, for example node 7 of 40:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xmohammad1/pg-node-auto-restart/main/pg-node-auto-restart.sh) install --slot 7/40
```

The installer prints the schedule and the next run:

```
installed /usr/local/bin/pg-node-auto-restart 1.1.0
containers: node
schedule : random moment 04:00:00-05:59:00 Tehran
next run : 2026-12-03 04:36:20 Tehran  (01:06:20 UTC)
```

Running the one-click command again updates the script and keeps your settings. Options you pass replace only those settings.

When run from a pipe, the installer downloads the published script to `/usr/local/bin/pg-node-auto-restart` and runs that copy, so the code that does the install is the code that stays installed. If the published version differs from the one you ran, it stops instead of installing something else. In that case set `PG_NODE_AUTO_RESTART_URL` to the raw URL you want installed.

## Random or slot

**Random (default).** Every night each node restarts at a random second between 04:00:00 and 05:59:00. This keeps the restarts spread out, but with many nodes some will still land close together:

| Nodes | Two nodes in the same second (chance per night) | Pairs less than 60 s apart (per night) |
|---|---|---|
| 20 | 5% | about 3 |
| 40 | 20% | about 13 |
| 60 | 39% | about 30 |

This matters because the panel sends every user to a node each time it reconnects, and on a large panel that keeps the panel's node worker busy for several seconds.

**Slot (`--slot K/N`).** The window is cut into N equal slots, and node K restarts at a random moment inside slot K. Each slot keeps its last part free (half the slot, at most 2 minutes), so two nodes are never closer than that. With 40 nodes in the default window, each node gets 3 minutes and restarts at a random moment in the first 90 seconds of its slot, so neighbours are at least 90 seconds apart. Give every node a different K, and use the same N everywhere.

| Command | Window | Restart moment |
|---|---|---|
| `install` | 04:00–06:00 | random, 04:00:00–05:59:00 |
| `install --slot 1/40` | 04:00–06:00 | random, 04:00:00–04:01:30 |
| `install --slot 2/40` | 04:00–06:00 | random, 04:03:00–04:04:30 |
| `install --slot 40/40` | 04:00–06:00 | random, 05:57:00–05:58:30 |
| `install --from 03:00 --to 05:00` | 03:00–05:00 | random, 03:00:00–04:59:00 |

## Commands

| Command | What it does |
|---|---|
| `pg-node-auto-restart status` | Shows the schedule, the next run in Tehran and UTC time, and the last runs. |
| `pg-node-auto-restart run --dry-run` | Checks each node's compose file and shows the `docker compose` commands it would run, without running them. |
| `pg-node-auto-restart run` | Restarts now, the same way the timer does. |
| `pg-node-auto-restart install [options]` | Installs or updates. Without options, the saved settings are kept. |
| `pg-node-auto-restart uninstall` | Removes the timer, the service, the settings and the script. |
| `pg-node-auto-restart --version` | Prints the version. |

Install options:

| Option | Default | Meaning |
|---|---|---|
| `--from HH:MM` | `04:00` | Window start, Tehran time |
| `--to HH:MM` | `06:00` | Window end, Tehran time. The window may cross midnight, e.g. `--from 23:30 --to 01:30`. |
| `--slot K/N` | none | This node is K of N, see [Random or slot](#random-or-slot) |
| `--random` | | Drops a saved slot and goes back to a random moment in the whole window |
| `--container NAME` | auto | Restart only the node in this container; repeat for several. `--container auto` goes back to auto-detect. |
| `--gap SEC` | `90` | Seconds between nodes when one server runs several |

Settings are saved in `/etc/default/pg-node-auto-restart`. To change them, run `install` again with options rather than editing the file, since the timer is written by `install`.

## How it works

- **systemd timer.** `OnCalendar=*-*-* 04:00:00 Asia/Tehran` plus `RandomizedDelaySec`, with `AccuracySec=1s` so the moment is not rounded to the minute. systemd draws a new delay for every run. `Persistent=false`, so a server that was off during the window does not restart pg-node right after boot. On systemd older than 235, which has no time zones in calendar specs, the same moment is written in the server's local time.
- **Finds the node by its image.** Every running container whose image is `pasarguard/node` (any tag, including `dev`) is restarted, whatever it is called (`pg-node`, `node`, `pg-node2`...). Several nodes on one server are restarted one after another, `--gap` seconds apart.
- **Recreates it with docker compose.** The compose file, project name and directory are read from the container's own compose labels, so `/opt/pg-node` and `/opt/pg-node2` each get their own file. The job runs `docker compose down --remove-orphans` and then `docker compose up -d` on that file. Because the container is created again, changes to `.env`, `docker-compose.yml` and a newly pulled image take effect, the same as with `pg-node restart`. `down` stops the whole compose project, so any other service in the same compose file is restarted too.
- **Checks the compose file first.** Before `down`, it runs `docker compose config -q`. If the compose file or `.env` does not load, the node is left running and the run is marked failed, so a broken edit never takes a node down for the rest of the night. If `down` fails, `up -d` still runs. If `up -d` fails, it is tried once more after 10 seconds.
- **Leaves stopped nodes alone.** A container that is not running is skipped, so a node you stopped on purpose stays stopped.
- **Checks the result.** After `up -d`, every container of the project must still be up 20 seconds later without having restarted again. Otherwise the run is marked failed, and `status` and `systemctl status pg-node-auto-restart` show it.
- **Logs to the journal** with Tehran time, including each `docker compose` command it ran: `journalctl -u pg-node-auto-restart`.

It runs `docker compose` itself instead of `pg-node restart` for two reasons. The `pg-node` CLI downloads its libraries from GitHub every time it runs. Without `-n`, it also keeps following the logs and never exits. A node container that was not created by docker compose is restarted with `docker restart`.

## Requirements

- Linux with systemd, root and bash 4 or newer.
- Docker, with PasarGuard node running in a container.
- `tzdata` with `Asia/Tehran`, present on Debian and Ubuntu.
- `curl`, only for the one-click install.

---

## راهنمای فارسی

این اسکریپت هر شب در یک لحظهٔ تصادفی بین ساعت ۴ تا ۶ صبح به وقت ایران، نود پاسارگارد (`pg-node`) را ری‌استارت می‌کند. زمان ری‌استارت هر شب از نو انتخاب می‌شود. به این ترتیب نودها با هم ری‌استارت نمی‌شوند و دو نود هم هر شب در یک زمان ثابت نمی‌مانند.

نصب با یک دستور (با کاربر root):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xmohammad1/pg-node-auto-restart/main/pg-node-auto-restart.sh) install
```

با کاربر معمولی و sudo:

```bash
curl -fsSL https://raw.githubusercontent.com/xmohammad1/pg-node-auto-restart/main/pg-node-auto-restart.sh | sudo bash -s -- install
```

- **حالت رندوم (پیش‌فرض):** هر نود در یک ثانیهٔ تصادفی بین ۰۴:۰۰ تا ۰۵:۵۹ ری‌استارت می‌شود. اما وقتی تعداد نودها زیاد است، بعضی ری‌استارت‌ها باز هم به هم نزدیک می‌افتند. مثلاً با ۴۰ نود، هر شب حدود ۱۳ جفت نود کمتر از یک دقیقه با هم فاصله دارند.
- **حالت slot:** اگر دستور نصب را با `--slot K/N` اجرا کنید، بازهٔ دوساعته به N قسمت مساوی تقسیم می‌شود و نود شمارهٔ K در زمانی تصادفی داخل قسمت خودش ری‌استارت می‌شود. مثلاً با ۴۰ نود، هیچ دو نودی کمتر از ۹۰ ثانیه از هم فاصله ندارند. به هر نود یک شمارهٔ متفاوت بدهید و N را برای همه یکی بگذارید. مثلاً برای نود ۷ از ۴۰ نود:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xmohammad1/pg-node-auto-restart/main/pg-node-auto-restart.sh) install --slot 7/40
```

- **بازهٔ دیگر:** با `--from 03:00 --to 05:00` بازهٔ زمانی را عوض کنید.
- **کانتینرها:** هر کانتینری که image آن `pasarguard/node` است، با هر اسمی، پیدا می‌شود. کانتینری که خاموش است دست نمی‌خورد.
- **آپدیت:** اگر دستور نصب را دوباره اجرا کنید، اسکریپت آپدیت می‌شود و تنظیمات قبلی می‌مانند.
- **روش ری‌استارت:** برای هر نود همان کاری انجام می‌شود که دستی با `docker compose -f /opt/pg-node/docker-compose.yml down --remove-orphans` و بعد `up -d` می‌کنید. مسیر فایل compose از خود کانتینر خوانده می‌شود، پس نود دوم در `/opt/pg-node2` هم فایل خودش را دارد. چون کانتینر از نو ساخته می‌شود، تغییرات `.env` و `docker-compose.yml` هم اعمال می‌شود.
- **بررسی قبل از خاموش کردن:** قبل از `down`، فایل compose و `.env` با `docker compose config` بررسی می‌شوند. اگر خطا داشته باشند، نود روشن می‌ماند و اجرا ناموفق ثبت می‌شود. اگر `up -d` شکست بخورد، ۱۰ ثانیه بعد یک بار دیگر امتحان می‌شود.
- **دستورها:** `pg-node-auto-restart status` زمان ری‌استارت بعدی را به وقت تهران نشان می‌دهد. `pg-node-auto-restart run --dry-run` فایل compose را بررسی می‌کند و فقط دستورهایی را که اجرا خواهد شد نشان می‌دهد. `pg-node-auto-restart uninstall` همه چیز را حذف می‌کند.
