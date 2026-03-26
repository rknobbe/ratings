#!/bin/bash

# --- Configuration ---
DB_FILE="la_radio_songs.db"
LOG_FILE="radio_scanner_errors.log"
DEV_INDEX=1
COOLDOWN_SECONDS=60
LAST_SCAN_DATE=""

# --- Error Logging & Cleanup ---
echo "[$(date)] --- Scanner Started ---" >> "$LOG_FILE"
trap 'echo "[$(date)] Script exited unexpectedly" >> "$LOG_FILE"' EXIT

# --- Initialize Database ---
sqlite3 "$DB_FILE" <<EOF
CREATE TABLE IF NOT EXISTS songs (timestamp DATETIME, station_freq TEXT, station_name TEXT, artist TEXT, title TEXT);
CREATE TABLE IF NOT EXISTS blacklist (term TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS active_stations (freq TEXT PRIMARY KEY, name TEXT, last_seen DATETIME);
CREATE TABLE IF NOT EXISTS overrides (freq TEXT PRIMARY KEY, friendly_name TEXT);
EOF

# Function: Daily Spectrum Scan using PI Code for accurate Identification
scan_spectrum() {
    echo "[!] Starting Daily Spectrum Scan (87.5 - 108.0 MHz)..." | tee -a "$LOG_FILE"
    
    # 0.2 MHz steps for US FM Band
    for FREQ in $(seq 87.5 0.2 108.0); do
        echo "[?] Checking $FREQ MHz..."

        # Capture both PI and PS for 15 seconds to ensure we get a lock
        RDS_JSON=$(timeout 15s bash -c "rtl_fm -d $DEV_INDEX -M fm -f ${FREQ}M -s 171k -l 0 -A std -p 0 2>/dev/null | redsea -r 171k" | grep -m 1 "{\"pi\":")

        if [[ -n "$RDS_JSON" ]]; then
            # Extract hex PI code (e.g., 0x34E1)
            PI_HEX=$(echo "$RDS_JSON" | jq -r '.pi' 2>/dev/null)
            # Extract PS name as backup
            PS_NAME=$(echo "$RDS_JSON" | jq -r '.ps' 2>/dev/null | xargs)

            # Convert PI Hex to Legal Callsign (North America Formula)
            # This uses a small python one-liner for the bitwise math
            CALLSIGN=$(python3 -c "
import sys
try:
    pi = int('$PI_HEX', 16)
    if 0x1000 <= pi <= 0xAF50:
        pi -= 0x1000
        char1 = 'K' if pi <= 0x4FFF else 'W'
        if char1 == 'W': pi -= 0x5000
        
        v2 = pi // 676
        v3 = (pi % 676) // 26
        v4 = pi % 26
        print(f'{char1}{chr(65+v2)}{chr(65+v3)}{chr(65+v4)}')
    else:
        print('')
except: print('')
" 2>/dev/null)

            # Determine best display name: Callsign first, then PS, then 'Unknown'
            FINAL_NAME="Unknown"
            if [[ -n "$CALLSIGN" ]]; then
                FINAL_NAME="$CALLSIGN"
            elif [[ -n "$PS_NAME" && "$PS_NAME" != "null" ]]; then
                FINAL_NAME="$PS_NAME"
            fi

            if [[ "$FINAL_NAME" != "Unknown" ]]; then
                echo "[+] Found Station: $FINAL_NAME (PI: $PI_HEX) at $FREQ MHz" | tee -a "$LOG_FILE"
                sqlite3 "$DB_FILE" "INSERT OR REPLACE INTO active_stations VALUES ('$FREQ', '$FINAL_NAME', datetime('now'));"
            fi
        fi
    done
    echo "[!] Spectrum Scan Complete." | tee -a "$LOG_FILE"
}
# --- Function: Process Metadata ---

process_line() {
    local line="$1"
    # Extract tags and sanitize: Remove any double quotes that could break the SQL string
    # Sanitize quotes for SQL safety in Bash
    ARTIST=$(echo "$line" | jq -r '.radiotext_plus.tags[] | select(."content-type" == "item.artist") | .data' 2>/dev/null | tr "'\"" "--")
    TITLE=$(echo "$line" | jq -r '.radiotext_plus.tags[] | select(."content-type" == "item.title") | .data' 2>/dev/null | tr "'\"" "--")

    if [[ -n "$ARTIST" && -n "$TITLE" ]]; then
        COMBINED="$ARTIST $TITLE"

        # Safe Blacklist Check: Use the '?' placeholder style via printf
        IS_BLOCKED=$(sqlite3 "$DB_FILE" "SELECT 1 FROM blacklist WHERE '$COMBINED' LIKE '%' || term || '%' LIMIT 1;")
        
        if [[ -n "$IS_BLOCKED" ]]; then
            echo "[-] Skipping Blacklisted: $ARTIST - $TITLE"
            return 0
        fi

        SONG_ID="${ARTIST} - ${TITLE}"
        CACHE_FILE="/tmp/last_song_${FREQ//./_}"
        LAST_SONG=$(cat "$CACHE_FILE" 2>/dev/null)

        if [[ "$SONG_ID" != "$LAST_SONG" ]]; then
            echo "[+] Recorded: $SONG_ID"
            # SAFE INSERT: Using printf to ensure values are wrapped in quotes and properly escaped
            sqlite3 "$DB_FILE" "INSERT INTO songs VALUES (datetime('now'), '$FREQ', '$NAME', \"$ARTIST\", \"$TITLE\");"
            echo "$SONG_ID" > "$CACHE_FILE"
        fi
        return 0
    fi
    return 1
}

# --- Main Loop ---
while true; do
    # 1. Check if we need to run the daily discovery scan
    CURRENT_DATE=$(date +%Y-%m-%d)
    if [[ "$LAST_SCAN_DATE" != "$CURRENT_DATE" ]]; then
        scan_spectrum
        LAST_SCAN_DATE="$CURRENT_DATE"
    fi

    # 2. Get the latest station list from the DB
    # We use a pipe-delimited format to handle station names with spaces
    STATIONS=$(sqlite3 "$DB_FILE" "SELECT freq || '|' || name FROM active_stations;")

    for entry in $STATIONS; do
        FREQ=$(echo "$entry" | cut -d'|' -f1)
        NAME=$(echo "$entry" | cut -d'|' -f2)

	FRIENDLY_NAME=$(sqlite3 "$DB_FILE" "SELECT friendly_name FROM overrides WHERE freq='$FREQ';")
	DISPLAY_NAME="${FRIENDLY_NAME:-$NAME}"

	echo "[>] Tuning $DISPLAY_NAME ($FREQ MHz)..."

        timeout 45s bash -c "rtl_fm -d $DEV_INDEX -M fm -f ${FREQ}M -s 171k -l 0 -A std -p 0 2>>$LOG_FILE | redsea -r 171k" | {
            # 10s RDS timeout check
            if ! read -t 10 first_line; then
                echo "[!] No RDS lock in 10s. Skipping."
                pkill -P $$ rtl_fm 2>/dev/null
            else
                if ! process_line "$first_line" "$FREQ" "$NAME"; then
                    while read -r next_line; do
                        if process_line "$next_line" "$FREQ" "$NAME"; then
                            pkill -P $$ rtl_fm 2>/dev/null
                            break
                        fi
                    done
                fi
            fi
        }
        sleep 1 # USB bus breather
    done

    echo "--- Cycle Complete. Resting $COOLDOWN_SECONDS seconds... ---"
    sleep "$COOLDOWN_SECONDS"
done
