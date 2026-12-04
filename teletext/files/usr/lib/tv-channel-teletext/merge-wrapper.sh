#!/bin/sh
# Merge a VBIT2 DVB teletext stream into ffplayout's MPEG-TS and re-multicast it.
#
#   239.1.1.1 (ffplayout) --> tsp [ + vbit2 --format ts ] --> 239.1.1.2
#
# Teletext goes on PID 999 and is signalled in the PITS-TV PMT as
# "teletext, eng, initial page 100". PID 999 is also hard-coded in the
# two XML files next to this script -- change all three together.
set -eu

CONF="${TELETEXT_CONF:-/etc/tv-channel-teletext/teletext.conf}"
LIB=/usr/lib/tv-channel-teletext
. "$CONF"

TELETEXT_PID=999
TEMP_SERVICE_ID=2      # short-lived service used only to resync the clock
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
    echo "waiting for $TELETEXT_SERVICE_DIR"
    sleep 5
done
echo "teletext service: $TELETEXT_SERVICE_DIR"

# What each stage does:
#  -a 1/2      add 1 null packet per 2 input packets: merge can only insert
#              into null packets and ffplayout's stream has none
#  merge       run vbit2 and slot its teletext packets into those nulls,
#              paced by vbit2's own PCR (real time). Restarted if it dies.
#  pat+inject  temporarily describe the teletext as its own service ...
#  svresync    ... so its PCR/PTS (which start at 0) can be shifted onto the
#              PITS-TV clock; players otherwise see wildly wrong timestamps
#  pmt         add PID 999 + teletext_descriptor to the real PITS-TV PMT
#  pat/filter  remove the temporary service, its PMT and leftover nulls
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
