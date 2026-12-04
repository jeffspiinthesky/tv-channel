# Adding VBIT2 teletext to the ffplayout TV channel

Goal: press the teletext button on the remote while watching PITS-TV, over
IPTV (TVHeadend → Dream) or DVB-T (HackRF), and get the VBIT2 teletext
service.

Done on `teletext.local` (Pi 4, Debian 13 trixie) on 2026-11-19.

## How it works

```
ffplayout ──► udp://239.1.1.1:5000   (video + audio only, unchanged)
                     │
                     ▼
      tv-channel-teletext.service  (TSDuck tsp)
        └─ runs a 2nd vbit2: --format ts --pid 999
                     │
                     ▼
              udp://239.1.1.2:5000   (video + audio + teletext)
                 │                 │
                 ▼                 ▼
          TVHeadend (IPTV)   tv-channel-dvbt-relay → GNU Radio → HackRF
```

* The existing `vbit2.service` (composite output through raspi-teletext)
  is left alone. A **second** vbit2 process reads the same page files and
  outputs DVB teletext as MPEG-TS.
* The web UI's HLS preview still reads 239.1.1.1. It doesn't need teletext.
* Teletext goes on **PID 999**. It's signalled in the PITS-TV PMT as
  *teletext, eng, initial page 100*.

### Why it isn't just "tsp merge"

Three problems came up along the way. Each one changed the design:

1. **vbit2 bug.** In `--format ts` mode vbit2 fills the end of each PES
   with `0xFF` bytes. That gives the stuffing data units a
   `data_unit_length` of `0xFF`, but EN 300 472 says it must be `0x2C`.
   Strict decoders, such as ffmpeg's `libzvbi_teletextdec` (used by many
   players), reject the whole packet, so no teletext shows. This is fixed
   with a one-line patch to vbit2 (Step 1). Upstream peterkvt80/vbit2 still
   has the bug.
2. **Clock mismatch.** vbit2's PCR/PTS start at 0, while the video's are in
   the billions. If they're left like that, players see teletext timestamps
   that are hours out. TSDuck's `svresync` plugin re-times one *service*
   onto another service's clock. So inside the `tsp` chain the teletext is
   briefly given its own service (service 2), re-timed onto PITS-TV's clock,
   then moved into PITS-TV's PMT, and service 2 is deleted.
3. **No room to insert.** `tsp -P merge` can only put packets where the main
   stream has null packets, and ffplayout's stream has none. `tsp
   --add-input-stuffing 1/2` adds nulls, and the leftovers are filtered out
   at the end.

Note: the older project notes (`dvb-t-hackrf-teletext-project-context.md`)
use `tsp -P pmt --add-descriptor ...`. **That option doesn't exist** in
TSDuck. Adding the descriptor needs an XML patch (Step 3).

---

## Prerequisites (already on the Pi)

* ffplayout outputting MPEG-TS to `udp://239.1.1.1:5000`
* VBIT2 installed the usual way (`~/vbit2`, `~/.local/bin/vbit2`, services
  in `~/.teletext-services/`, selected with `vbit-config`)
* TSDuck (`sudo apt install tsduck`; version 3.44 was used here)

---

## Step 1 – Fix vbit2's TS stuffing bug

The fix is on the `master` branch of the
[jeffspiinthesky/vbit2](https://github.com/jeffspiinthesky/vbit2) fork
(commit `5874277`, merged in
[PR #1](https://github.com/jeffspiinthesky/vbit2/pull/1)). The fork's
`master` is upstream peterkvt80/vbit2 plus this fix. To use it:

```bash
cd ~/vbit2
git remote add fork https://github.com/jeffspiinthesky/vbit2.git   # if not already there
git fetch fork
git merge fork/master
make -j4
```

`git merge` brings the fix into whatever branch you build from.

Or make the change by hand on whatever branch you build from. Edit
`service.cpp`. In `Service::_packetOutput`, under
`case Configure::OutputFormat::TS:`, add one line after `padding.fill(0xff);`:

```cpp
                    std::array<uint8_t, 46> padding;
                    padding.fill(0xff);
                    padding[1] = 0x2c; // stuffing data_unit_id 0xFF must still carry data_unit_length 0x2C (EN 300 472)
```

Then rebuild and commit:

```bash
make -j4
git commit -am "Fix DVB-TXT stuffing data units in TS output"
```

`~/.local/bin/vbit2` is a symlink to `~/vbit2/vbit2`, so the fixed binary is
used straight away. The running composite `vbit2.service` doesn't use TS
mode, so it isn't affected.

> On the Pi, vbit2 is built from local branch `pi/self-repair+ts-fix`:
> `fix/teletext-update-self-repair` plus this fix. **If you check out a
> branch without the fix and rebuild**, teletext will disappear in
> ffmpeg-based players. Upstream peterkvt80/vbit2 doesn't have the fix yet.

## Step 2 – Configuration file

`/etc/tv-channel-teletext/teletext.conf`:

```sh
# Sourced by /usr/lib/tv-channel-teletext/merge-wrapper.sh (plain POSIX shell).

# Where ffplayout's plain (no-teletext) stream comes from.
INPUT_ADDR=239.1.1.1:5000

# Where the combined channel (video + audio + teletext) is sent.
# Point TVHeadend and /etc/tv-channel-dvbt/dvbt.conf at THIS address.
OUTPUT_ADDR=239.1.1.2:5000

# Service id of the TV channel inside ffplayout's stream (PITS-TV = 1).
SERVICE_ID=1

# VBIT2 service dir. Empty = follow the service selected in
# ~/.teletext-services/config.json (same one vbit-config uses).
TELETEXT_SERVICE_DIR=

VBIT2_BIN=/home/pi/.local/bin/vbit2
```

To find the service id and PIDs of your own stream:

```bash
timeout 8 tsp -I ip 239.1.1.1:5000 -P until --seconds 5 -P analyze -O drop
```

(PITS-TV: service 1, PMT PID 4096, video 256 = PCR PID, audio 257.)

## Step 3 – The two TSDuck XML files

`/usr/lib/tv-channel-teletext/teletext-pmt-patch.xml` adds the teletext
component and its `teletext_descriptor` to the real PMT:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<tsduck>
  <PMT>
    <component elementary_PID="999" stream_type="0x06" x-node="add">
      <teletext_descriptor>
        <teletext language_code="eng" teletext_type="1" page_number="100"/>
      </teletext_descriptor>
    </component>
  </PMT>
</tsduck>
```

TSDuck works out the magazine/BCD encoding from `page_number="100"`, giving
descriptor bytes `56 05 65 6E 67 09 00`. You can test a patch offline before
using it live:

```bash
tstables capture.ts --pid 4096 --max-tables 1 --xml-output pmt.xml
tsxml pmt.xml --patch teletext-pmt-patch.xml --output patched.xml
tstabcomp patched.xml -o pmt.bin && tstabdump pmt.bin   # shows "full page: 100"
```

`/usr/lib/tv-channel-teletext/teletext-temp-service-pmt.xml` is the PMT for
the short-lived service 2 that `svresync` needs:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<tsduck>
  <PMT version="0" current="true" service_id="2" PCR_PID="999">
    <component elementary_PID="999" stream_type="0x06"/>
  </PMT>
</tsduck>
```

## Step 4 – The wrapper script

`/usr/lib/tv-channel-teletext/merge-wrapper.sh` (mode 755):

```sh
#!/bin/sh
set -eu

CONF="${TELETEXT_CONF:-/etc/tv-channel-teletext/teletext.conf}"
LIB=/usr/lib/tv-channel-teletext
. "$CONF"

TELETEXT_PID=999       # also hard-coded in both XML files
TEMP_SERVICE_ID=2
TEMP_PMT_PID=1001

if [ -z "${TELETEXT_SERVICE_DIR:-}" ]; then
    TELETEXT_SERVICE_DIR=$(python3 - <<'PY'
import json, os
cfg = json.load(open(os.path.expanduser("~/.teletext-services/config.json")))
sel = cfg["settings"]["selected"]
print(next(s["path"] for s in cfg["installed"] if s["name"] == sel))
PY
)
fi

# Service files live on the NAS (automounted) -- wait for them.
until [ -d "$TELETEXT_SERVICE_DIR" ]; do
    echo "waiting for $TELETEXT_SERVICE_DIR"; sleep 5
done

exec tsp --realtime --add-input-stuffing 1/2 \
    -I ip "$INPUT_ADDR" \
    -P merge "$VBIT2_BIN --dir $TELETEXT_SERVICE_DIR --format ts --pid $TELETEXT_PID" \
        --no-psi-merge --no-pcr-restamp --restart --restart-interval 2000 \
    -P pat --add-service "$TEMP_SERVICE_ID/$TEMP_PMT_PID" \
    -P inject "$LIB/teletext-temp-service-pmt.xml" --pid "$TEMP_PMT_PID" --inter-packet 1000 \
    -P svresync "$TEMP_SERVICE_ID" --service-reference "$SERVICE_ID" \
    -P pmt --service "$SERVICE_ID" --patch-xml "$LIB/teletext-pmt-patch.xml" \
    -P pat --remove-service "$TEMP_SERVICE_ID" \
    -P filter --negate --pid 0x1FFF --pid "$TEMP_PMT_PID" \
    -O ip "$OUTPUT_ADDR"
```

What each stage does:

| Stage | Purpose |
|---|---|
| `--realtime` | Live-stream buffering. Without it tsp buffers about 10,000 packets before passing them on. |
| `--add-input-stuffing 1/2` | Adds 1 null packet per 2 input packets so `merge` has slots to fill. 1/2 leaves enough room even when the video bitrate dips. |
| `-P merge "vbit2 …"` | Runs vbit2 and inserts its packets into the nulls, paced by vbit2's own PCR (real time, about 400 kbit/s). `--restart` restarts vbit2 if it dies. `--no-psi-merge` because vbit2 outputs no PAT/PMT. `--no-pcr-restamp` keeps vbit2's PCR and PTS consistent for the next step. |
| `-P pat --add-service` + `-P inject` | Temporarily describe PID 999 as service 2. |
| `-P svresync 2 --service-reference 1` | Shift service 2's PCR/PTS onto PITS-TV's clock. |
| `-P pmt … --patch-xml` | Add PID 999 + teletext descriptor to PITS-TV's PMT. This is re-applied whenever ffplayout sends a new PMT. |
| `-P pat --remove-service` + `-P filter` | Remove service 2, its PMT PID and any unused nulls. |
| `-O ip` | Multicast the result. |

Things that didn't work, so you don't try them again:

* Running vbit2 through a second `tsp` inside the merge command (to give it
  its own PAT/PMT) stalled, and nothing reached the merge. That's why the
  temporary service is built in the main chain with `pat` + `inject`.
* `tsp -P inject` needs `--inter-packet` here. `--bitrate` fails with
  "input bitrate unknown" on a live UDP input.

## Step 5 – systemd service

`/etc/systemd/system/tv-channel-teletext.service`:

```ini
[Unit]
Description=Merge VBIT2 teletext into the TV channel (239.1.1.1 -> 239.1.1.2)
After=ffplayout.service network-online.target
Wants=network-online.target

[Service]
Type=simple
User=pi
Group=pi
ExecStart=/usr/lib/tv-channel-teletext/merge-wrapper.sh
Restart=always
RestartSec=5
# tsp locks its 16MB packet buffer in RAM when allowed to
LimitMEMLOCK=32M

[Install]
WantedBy=multi-user.target
```

It runs as `pi` because vbit2 and the service config live in `/home/pi`.

Install and start (from a copy of this folder's `files/` directory on the Pi):

```bash
sudo install -D -m 644 etc/tv-channel-teletext/teletext.conf /etc/tv-channel-teletext/teletext.conf
sudo install -D -m 755 usr/lib/tv-channel-teletext/merge-wrapper.sh /usr/lib/tv-channel-teletext/merge-wrapper.sh
sudo install -m 644 usr/lib/tv-channel-teletext/*.xml /usr/lib/tv-channel-teletext/
sudo install -m 644 etc/systemd/system/tv-channel-teletext.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now tv-channel-teletext
```

## Step 6 – Check the output

```bash
# Structure: service 1 should list PIDs 256,257,999,4096, with 999 = "Teletext (eng, Initial Teletext page)"
timeout 25 tsp -I ip 239.1.1.2:5000 -P until --seconds 20 -O file live.ts
tsp -I file live.ts -P analyze -O drop

# Content: decode page 100 as text
ffmpeg -hide_banner -loglevel quiet -txt_format text -txt_page 100 \
       -i live.ts -map 0:2 -c:s srt -y live.srt && head -20 live.srt
```

You should see the Webfax 2 index page. In the analyze output, the
teletext PTS values should sit within the same range as the video's.

## Step 7 – Point the DVB-T path at the new stream

In `/etc/tv-channel-dvbt/dvbt.conf` (the original is saved as
`dvbt.conf.pre-teletext`):

```sh
FFPLAYOUT_MULTICAST_ADDR=239.1.1.2
```

Add a drop-in so the relay always brings the merger up with it.
`/etc/systemd/system/tv-channel-dvbt-relay.service.d/teletext.conf`:

```ini
[Unit]
Wants=tv-channel-teletext.service
After=tv-channel-teletext.service
```

```bash
sudo systemctl daemon-reload
```

**Bitrate headroom:** the merged stream measured about 4.2 Mbit/s (video
about 3.5, teletext about 0.46). The 8 MHz 2K/QPSK/½/¼ DVB-T profile carries
4.976 Mbit/s. That fits, but it's tighter than before. If the relay's
"buffered backlog" keeps growing during busy scenes, lower ffplayout's video
bitrate a little. Don't go back to the 6 MHz profile (3.732 Mbit/s): it no
longer fits.

## Step 8 – Point TVHeadend at the new stream

In the TVHeadend web UI:

1. **Configuration → DVB Inputs → Muxes**.
2. Find the IPTV mux whose URL is `udp://239.1.1.1:5000`, select it and
   click **Edit**.
3. Change **URL** to `udp://239.1.1.2:5000` and click **Save**.

**If the mux URL is an ffmpeg `pipe://`** (as on this setup), ffmpeg's
default stream selection keeps only one video and one audio stream and
silently drops teletext. Add `-map 0` and copy every stream with `-c copy`:

```
pipe:///usr/bin/ffmpeg -loglevel fatal -i udp://239.1.1.2:5000 -map 0 -c copy -f mpegts -mpegts_service_type 0x01 pipe:1
```

ffmpeg keeps the teletext descriptor (eng, initial page 100) but renumbers
the PIDs, so teletext comes out on PID 258 instead of 999. Players don't
care.

Because the existing mux is edited rather than replaced, the service and
channel mapping stay the same (same service id 1). TVHeadend picks up the
new PMT the next time the mux is tuned. Under
**Configuration → DVB Inputs → Services**, the PITS-TV service should then
list a *TELETEXT* stream (PID 999) next to the H264 and AAC streams.

If the Dream player shows video but the teletext button does nothing:

* Check the stream profile the player uses. **pass** (MPEG-TS
  pass-through) sends PID 999 unchanged. Transcoding profiles may drop it.
* If teletext worked earlier but now only shows a spinner (seen once
  after a show change), restart Dream completely. That fixed it, and the
  stream checked out fine across show changes.
* Test with VLC on a PC: open the channel's TVHeadend URL
  (`http://<tvh>:9981/stream/channel/<uuid>?profile=pass`), then
  **View → Teletext** (or the subtitle/teletext menu). If VLC shows page
  100, the stream is fine and the issue is player support.

---

## Day-to-day notes

* Pages update by themselves. The second vbit2 watches the same page files
  as the composite one, so `teletext-update.timer` changes show up on the
  TV channel too.
* Switching teletext service with `vbit-config`: restart the merger with
  `sudo systemctl restart tv-channel-teletext`. It reads the selected
  service at start-up.
* Logs: `journalctl -u tv-channel-teletext -f`
* Turning teletext off: `sudo systemctl stop tv-channel-teletext`. Any
  consumers on 239.1.1.2 will then get nothing, so point them back at
  239.1.1.1 if you leave it off.
* CPU cost: tsp uses about 16% of one core on the Pi 4, plus a few percent
  for the second vbit2.

## Files in this folder

`files/` mirrors exactly what was installed on the Pi:

```
files/etc/tv-channel-teletext/teletext.conf
files/etc/systemd/system/tv-channel-teletext.service
files/etc/systemd/system/tv-channel-dvbt-relay.service.d/teletext.conf
files/usr/lib/tv-channel-teletext/merge-wrapper.sh
files/usr/lib/tv-channel-teletext/teletext-pmt-patch.xml
files/usr/lib/tv-channel-teletext/teletext-temp-service-pmt.xml
```
