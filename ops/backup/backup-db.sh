#!/usr/bin/env bash
# Kopia bazy produkcyjnej: zrzut przez SSH -> kontrola -> zstd -> age -> dysk lokalny i chmura.
# Uruchamiany na komputerze domowym, serwer nie ma dostępu do kopii. Opis: DEPLOYMENT.md.
set -euo pipefail
umask 077

CONFIG_DIR="${AFTERWORD_BACKUP_CONFIG:-$HOME/.config/afterword-backup}"
source "$CONFIG_DIR/config.env"
: "${SSH_TARGET:?}" "${SSH_KEY:?}" "${DB_CONTAINER:?}" "${LOCAL_DIR:?}" "${REMOTE_DIR:?}"
KEEP_DAILY="${KEEP_DAILY:-30}"
KEEP_MONTHLY="${KEEP_MONTHLY:-12}"

fail() { echo "BŁĄD: $*" >&2; exit 1; }

# Niezaszyfrowany zrzut istnieje tylko w pamięci RAM (tmpfs) i znika po zakończeniu.
work="$(mktemp -d "${XDG_RUNTIME_DIR:?}/afterword-backup.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Hasło bierze kontener z własnego środowiska, więc nie przechodzi przez ten komputer.
ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15 "$SSH_TARGET" \
  "docker exec $DB_CONTAINER sh -c 'MYSQL_PWD=\"\$MARIADB_PASSWORD\" exec mariadb-dump -u\"\$MARIADB_USER\" --single-transaction --quick --hex-blob --no-tablespaces \"\$MARIADB_DATABASE\"'" \
  > "$work/dump.sql"

tail -n 5 "$work/dump.sql" | grep -q '^-- Dump completed' || fail "zrzut jest niekompletny"
for table in users books flyway_schema_history; do
  grep -q "^CREATE TABLE \`$table\`" "$work/dump.sql" || fail "w zrzucie brakuje tabeli $table"
done

# Miesięczna to pierwsza udana kopia w danym miesiącu.
mkdir -p "$LOCAL_DIR/daily" "$LOCAL_DIR/monthly"
daily="daily/afterword-$(date +%F).sql.zst.age"
monthly="monthly/afterword-$(date +%Y-%m).sql.zst.age"
zstd -q -c "$work/dump.sql" | age -R "$CONFIG_DIR/recipient.txt" -o "$work/backup.age"
cp "$work/backup.age" "$LOCAL_DIR/$daily.partial"
mv "$LOCAL_DIR/$daily.partial" "$LOCAL_DIR/$daily"
[[ -e "$LOCAL_DIR/$monthly" ]] || cp "$LOCAL_DIR/$daily" "$LOCAL_DIR/$monthly"

upload() {
  local file="$1" local_md5 remote_md5
  rclone copyto "$LOCAL_DIR/$file" "$REMOTE_DIR/$file"
  local_md5="$(md5sum < "$LOCAL_DIR/$file" | cut -d' ' -f1)"
  remote_md5="$(rclone md5sum "$REMOTE_DIR/$file" | cut -d' ' -f1)"
  [[ "$local_md5" == "$remote_md5" ]] || fail "suma kontrolna w chmurze się nie zgadza: $file"
}
upload "$daily"
upload "$monthly"

# Rotacja po liczbie plików, nie po wieku: po długiej przerwie stare kopie zostają.
rotate() {
  local dir="$1" keep="$2" name
  { find "$LOCAL_DIR/$dir" -maxdepth 1 -name 'afterword-*.sql.zst.age' -printf '%f\n' | sort -r | tail -n "+$((keep + 1))"; } |
    while read -r name; do rm -- "$LOCAL_DIR/$dir/$name"; done
  rclone lsf --files-only --include 'afterword-*.sql.zst.age' "$REMOTE_DIR/$dir" | sort -r | tail -n "+$((keep + 1))" |
    while read -r name; do rclone deletefile "$REMOTE_DIR/$dir/$name" < /dev/null; done
}
rotate daily "$KEEP_DAILY"
rotate monthly "$KEEP_MONTHLY"

echo "OK: $daily ($(stat -c %s "$LOCAL_DIR/$daily") B), lokalnie i w chmurze"
