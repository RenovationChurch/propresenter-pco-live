# PCOSync (propresenter-pco-live)

Keeps **Planning Center Services LIVE** on the same item as **ProPresenter**, so LIVE records your actual service times without anyone clicking along.

PCOSync is a native macOS menu-bar app. It runs in the background on the ProPresenter Mac. You monitor and configure it from a web dashboard at **http://127.0.0.1:8642**.

It doesn't blindly press "next". Each time ProPresenter settles on a playlist item, it works out which PCO plan item that is, reads where LIVE actually is, and moves LIVE only if they differ. Re-firing a cue does nothing. Jumping back or skipping ahead lands LIVE on the right item.

> **Status:** the Planning Center side has been checked against the real API with read-only calls (see [docs/API_NOTES.md](docs/API_NOTES.md)). The sync engine is covered by tests and has been run end to end against mock servers. Not yet tested: a real ProPresenter, and any armed run (one that writes to LIVE) against real Planning Center. Do the test plan below before using it on a Sunday.

## What it does, and what it won't do

- **Auto-arm is the default.** It runs in dry-run (showing what it *would* do, writing nothing to Planning Center) until shortly before each service time, arms itself for the services, and goes back to dry-run after the last one (see below). Whichever mode you pick in the menu bar or dashboard is remembered across restarts and reboots.
- **It takes LIVE control.** Only one controller can drive LIVE. When armed, it takes control if nobody has it. If a person already has control, it does **not** take over unless you turn on "Take LIVE control even if a person already has it".
- It **never** moves LIVE for an item on your ignore list, an item with no match, or a header. The activity feed says why.
- It **never** acts when ProPresenter or Planning Center can't be reached. It retries and shows the problem on the dashboard.
- Whatever ProPresenter already shows when it starts or arms is left alone unless a service is under way, or it was cued in that service's preroll (the countdown). A slide left up from a run-through never moves LIVE: it waits for the next cue.
- When armed, it only moves LIVE around service times: from 20 minutes before each service until 3 hours after it starts. Rehearsals, run-throughs and mid-week tests never record times.
- When you stop or quit it, it gives LIVE control back, but only if it still holds it.

## Install (on the ProPresenter Mac)

You need macOS 13 or newer (Apple Silicon or Intel).

1. Download **PCOSync.zip** from the [latest release](https://github.com/RenovationChurch/propresenter-pco-live/releases/latest), unzip it, and drag **PCOSync** into **Applications**.
2. Open it. The first time, macOS may say it can't verify the developer (the app isn't notarized by Apple): click **Done**, then **System Settings › Privacy & Security**, scroll down and click **Open Anyway**. An icon appears in the menu bar, and the dashboard opens in your browser.
3. **Start at login:** click the menu-bar icon › **Open at Login**.

**Updating:** quit PCOSync from its menu-bar icon, replace the app in Applications with the new download, and open it again. Settings and credentials are kept. The dashboard header and the log show the version.

**Build it yourself instead:** install Apple's Command Line Tools (`xcode-select --install`), then:
```sh
git clone https://github.com/RenovationChurch/propresenter-pco-live.git
cd propresenter-pco-live
scripts/install.sh
```
This builds `PCOSync.app`, copies it to `/Applications` and starts it. To update, run `git pull && scripts/install.sh`.

### Publishing a release

On GitHub: **Actions › Release › Run workflow**, enter the new version (e.g. `1.2.0`), and run it. In about 10 minutes the release appears under **Releases** with `PCOSync.zip` attached (one app for Apple Silicon and Intel). It runs the tests first and won't publish if they fail. Pushing a tag like `v1.2.0` does the same.

## First-time setup (in the dashboard)

Open **http://127.0.0.1:8642** (or menu-bar icon › **Open Dashboard…**) and go to **Settings**.

1. **ProPresenter:** ProPresenter › Settings › Network: enable Network and note the port. Enter the host (`127.0.0.1` if it's this Mac) and the port.
2. **Planning Center credentials:** create a Personal Access Token at <https://api.planningcenteronline.com/oauth/applications>. The token's user needs permission to control LIVE on the service type. Paste the Application ID and Secret, then click **Save & test**. They're checked before saving. They're stored only on this Mac, readable only by your user account, and are never shown again.
3. **Plan:** leave it on **Automatic**. It follows whichever plan with songs is on now or comes up next, in any service type: the Sunday plan most weeks, a multi-day Easter plan, or a Christmas plan in Other Events. It moves on to the next plan by itself after the last service. Plans without songs (workshops, team nights) are skipped. (To pin one service type, pick "Next upcoming plan in the service type" and choose the **Service type**.)
4. Click **Save settings**, then **Test connections**.

## Check the mapping (read-only)

Open the service playlist in ProPresenter and click any item in it. Then open the **Mapping** tab.

Every item that should move LIVE should show a PCO item, with how sure the match is (*sure*, *likely* or *best guess*). Anything that shouldn't (loops, announcement slides, backups) should show `— no move —` or `Never move LIVE`. Below the table, **Plan items with no ProPresenter slide** lists what LIVE will pass over. Yellow banners flag things to double-check, like "ProPresenter says Week 3 but the plan says Week 4".

**To fix a match, pick the right PCO item in that row.** Then choose how long it should last:

- **Just this plan** (the blue button) uses that match for this plan only. No rule is saved, and next week's plan matches as usual. It points at the exact plan item you picked, so it can tell two copies of the same song apart. These picks show under **Picks for this plan only**, where you can remove them. They win over rules. Choosing **Never move LIVE** then **Just this plan** skips that slide for this plan only.
- **Rule** also catches next week's version of the name. It drops 16x9/4:3 tags and turns numbers into `#`, and the PCO side leaves off " - Person". Picking MESSAGE for "Gospel of John - Week 8 (Message) 16X9" saves `gospel of john week # message → MESSAGE`, which matches Week 9 with a new speaker too.
- **"…" only** saves the exact name.
- Picking **Never move LIVE** adds the name (or the rule) to the never-move list.

Picks and rules take effect immediately, even mid-service. The **Matching rules** and **Never move LIVE for** lists under the table show what's saved; you can remove entries or type new ones. In a rule's ProPresenter name, `#` is any number and `*` is any words; the never-move list also takes `regex:` patterns.

How matching works, in order:
1. **Picks for this plan only:** from the Mapping tab. Always win.
2. **Ignore list:** never moves LIVE.
3. **Headers:** never move LIVE.
4. **Rules:** your ProPresenter-name → PCO-title rules from the Mapping tab. Win over everything below. An exact name beats a wildcard rule.
5. **Best guess:** each playlist entry is compared with each plan item:
   - **Title.** Case, punctuation, accents, plurals, `&`/`and` and aspect-ratio tags ("Closing 16X9") are ignored. The person after a dash is ignored too ("Baptisms" = "BAPTISMS - Joey"), joined words count ("Pre-roll" = "PREROLL SLIDES"), and one name may contain the other ("Bumper" = "SERMON BUMPER", "Closing" = "HOST CLOSING - Jon").
   - **Description.** Most words of the name appear at the top of the item's description in PCO ("Gospel of John - Week 3" = "MESSAGE - Jon", described "Gospel of John Week 4").
   - **Position.** For playlists ProPresenter built from the PCO plan: the Nth PCO-linked entry = the Nth plan item, when the counts agree.

   Then the whole playlist is lined up against the whole plan **in order**. That's what keeps repeated songs straight: the 1st "What A Worthy Name" in the playlist goes to the one before the baptisms, the 2nd to the one after. Entries you add by hand in between don't throw anything off. Two entries side by side for one plan item ("Closing" and "Closing 16X9") both match it.
6. **A song used twice but in the playlist once:** LIVE goes to the next copy ahead of where it is, so the same slide works for the opener and the closer.

## Running it

The dashboard shows what ProPresenter is on, where LIVE is, who controls LIVE, the plan with LIVE highlighted, and a feed of every decision.

| Control | What it does |
|---|---|
| **Auto-arm at service times** | Dry-run until a service time comes up, armed while one is on, then gives LIVE control back. The default. |
| **Dry-run** | Follow ProPresenter and report what it would do. Writes nothing. |
| **Arm now…** | Follow ProPresenter and move LIVE now. Asks to confirm first. |
| **Stop** | Stop following. Releases LIVE control if PCOSync holds it. |
| **Pause / Resume** | Keep running but don't move LIVE. |
| **Service time: Previous / Next / Automatic** | Override the service time (e.g. 10:50 after 9:00). Rarely needed: **Automatic** (the default) follows LIVE and starts the next service on its own. |
| **Reload plan** | Re-fetch the plan after editing it in PCO. It also refreshes every 5 minutes on its own. |

The menu-bar icon shows the state at a glance. It's the Planning Center Services mark with **AUTO** in auto-arm mode (red while armed for a service), or **ARM** in red / **DRY** when you've picked one of those (no text when stopped). A warning triangle means it can't reach ProPresenter or Planning Center, and a filled pause circle means it's paused. The same controls are in its menu.

**Start syncing when the app launches** (on by default) starts it at login. **…starting in** picks how: **Auto-arm** (the default), **Dry-run** or **Armed**. Choosing a mode from the menu bar or dashboard sets this too, so it sticks after a restart or reboot. Turn on **Open at Login** in the menu bar so it comes back after a reboot.

### End of service

Settings › Service times › **A service ends at this PCO item** (default `DISMISSAL`) names the plan item that ends a service. Case and punctuation are ignored, and "DISMISSAL - Jon" counts too. To allow other names, separate them with commas (`DISMISSAL, BENEDICTION`). If the plan has none of them, **the plan's last item** ends the service. Once LIVE reaches it during a service:

- When armed, LIVE steps straight past it, so DISMISSAL records no time and PCO shows when the service really ended. Between services LIVE waits at the next service's start (after the last one, it finishes). If PCO won't move past it, LIVE stays on it.
- With **Auto-arm**, it then gives LIVE control back and goes to dry-run until 5 minutes before the next service, just like before the first one.
- That service is over. Cues after it don't move LIVE until the next service's lead time ("A service starts this many minutes early", 20 min by default). Then the next cue starts the next service.
- After the **last** service, nothing moves LIVE, and Auto-arm disarms right away.
- A DISMISSAL left over in LIVE from a rehearsal doesn't count: LIVE has to arrive there after the service's start time. A run-through that ends on DISMISSAL in the preroll never ends the service.

Leave the setting empty to end services by the clock only.

### Auto-arm

With **Auto-arm**, nobody has to press Arm on Sunday:

- It runs in dry-run until **5 minutes before** the first service time (Settings › Service times › "Auto-arm this many minutes before a service"). Then it arms and takes LIVE control. If the countdown was cued in the preroll, LIVE catches up to it; a slide left up from the run-through is ignored until the next cue.
- When LIVE reaches the **end-of-service item** (see below), it gives LIVE control back and goes back to dry-run, then arms again 5 minutes before the next service (10:45 for a 10:50). Nothing is armed or recording between services.
- If the end item never comes up, a service stays armed until 3 hours after it starts ("A service can run this many minutes"), or straight into the next service if that comes first. The dashboard says when it will next arm or disarm. **AUTO** shows in the header and the menu bar, red while armed.
- Services on different days (Saturday night and Sunday morning, Christmas Eve) arm and disarm separately.
- A plan with no service times in PCO never auto-arms. The dashboard says so; press **Arm** if you need it.
- If you **Pause** before it arms, it stays paused after arming.

It's the everyday setup out of the box; just keep **Open at Login** on in the menu bar.

### Multiple service times

LIVE runs through the 9:00 items, then the 10:50 items. From 20 minutes before a service starts (preroll), ProPresenter going back to the start of the playlist moves LIVE into that service instead of rewinding the last one. If the 9:00 runs long, moving *forward* (the closing song at 10:35) stays in the 9:00. This works for any number of services over any number of days (Easter, Christmas).

On **Automatic** plan, it also moves from one plan to the next by itself: once the next plan's first service is within the lead time, that plan takes over, even if the last plan's 3-hour window hasn't run out (a morning service and an evening event in another service type, for example). It checks for the next plan every 5 minutes ("Re-fetch plan every").

If you ever need to, **Previous** / **Next** under Service time override it, and **Automatic** goes back to the clock. Settings › Service times sets the lead time and how long a service can run.

## Testing on a dummy plan (do this before any Sunday)

1. In PCO, create a throwaway plan (not a Sunday plan) with a few items and a header.
2. In Settings, pick its **Service type**, set **Plan** to that test plan (click "Load plans"), turn off **Only move LIVE around service times** (unless the test plan has a service time right now), and save. Check the **Mapping** tab.
3. **Arm** and click through ProPresenter: forward, re-fire, jump back, skip ahead, an ignored item. Watch the activity feed.
4. In PCO, check the plan's recorded times and the **LIVE: Recorded Times** report. Note whether API-driven moves record the same as manual clicks.
5. **Stop**, set Plan back to **Automatic**, turn **Only move LIVE around service times** back on, and save.

## Service-day checklist

- [ ] ProPresenter open, Network enabled, service playlist loaded.
- [ ] PCOSync running (menu-bar icon), dashboard shows both dots green.
- [ ] **Mapping** tab: every expected item maps.
- [ ] **Mapping** tab: no yellow banners, and the "no ProPresenter slide" list looks right.
- [ ] Nobody else needs LIVE control (PCOSync will hold it).
- [ ] **Arm** (skip if it's on **Auto-arm**: the header shows **AUTO** and the dashboard says when it arms).
- [ ] Between services: nothing to do. The next service starts on its own.
- [ ] After service: **Stop** (skip on **Auto-arm**: it disarms and gives LIVE control back on its own).

## Where things live

| What | Where |
|---|---|
| Settings | `~/Library/Application Support/PCOSync/config.json` |
| PCO credentials | `~/Library/Application Support/PCOSync/credentials.json` (mode 600) |
| Log | `~/Library/Logs/PCOSync/pcosync.log` (rotated at 2 MB, 5 kept). Also in the dashboard's **Log** tab. |

Credentials are never logged. A filter redacts them if one ever slips into a message.

**Dashboard access:** by default the dashboard only answers on this Mac (127.0.0.1). To open it from another computer (e.g. the tech booth laptop), turn on **Allow other computers to open this dashboard** in Settings, set a password, and restart PCOSync. Then browse to `http://<this-mac's-ip>:8642`. The username can be anything. Only do this on a network you trust: it's plain HTTP.

## Development

The code is a Swift package:

- `Sources/PCOSyncCore`: the sync engine, matcher, Planning Center and ProPresenter clients, settings, log, and the web server, API and dashboard. It's plain Foundation and builds on Linux too.
- `Sources/PCOSync`: the app entry point and the macOS menu bar.
- `Tests/PCOSyncCoreTests`: engine, matcher, client, service and web API tests against in-memory fakes of both APIs.

```sh
swift test                 # all tests
swift build                # debug build
scripts/build-app.sh       # build/PCOSync.app
```

To try it with no ProPresenter or PCO, run the mock servers (`pip install httpx` first):
```sh
python3 tools/mock_servers.py                     # fake PCO on :8765, fake ProPresenter on :50001
# in another terminal:
PCO_BASE_URL=http://127.0.0.1:8765 swift run PCOSync --headless --data-dir /tmp/pcosync-dev
```
Open http://127.0.0.1:8642, enter any Application ID and Secret, set Plan to "Next upcoming plan in the service type", pick the "Sunday" service type, and turn off "Only move LIVE around service times" (the mock plan's times are in the past). Type item numbers into the mock-server terminal to "fire" ProPresenter cues. `live` shows fake LIVE and `grab` makes someone else take control.

`PCOSync --headless` runs without the menu bar (Ctrl-C to stop). `--data-dir DIR` keeps settings and logs in DIR. `--port N` changes the dashboard port.

### Legacy Python CLI

The original Python command-line tool is still in `pcosync/` (`pip install -e . && python -m pcosync --help`). It reads `config.toml` (see `config.example.toml`) and the `PCO_APP_ID` / `PCO_SECRET` environment variables. It's kept as a fallback while the app is proven. The mock servers in `tools/` and the Python tests use it.
