#!/usr/bin/env bash
# Próbne odtworzenie: pobiera najnowszą kopię z chmury, wgrywa do pustej, tymczasowej MariaDB
# i porównuje z produkcją liczbę wierszy i sumy kontrolne tabel. Produkcję tylko czyta.
# Użycie: restore-test.sh <plik-z-kluczem-prywatnym-age>   ("-" = klucz ze standardowego wejścia)
set -euo pipefail
umask 077

KEY="${1:?podaj plik z kluczem prywatnym age albo -}"
CONFIG_DIR="${AFTERWORD_BACKUP_CONFIG:-$HOME/.config/afterword-backup}"
source "$CONFIG_DIR/config.env"

work="$(mktemp -d "${XDG_RUNTIME_DIR:?}/afterword-restore.XXXXXX")"
container="afterword-restore-test-$$"
trap 'docker rm -fv "$container" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

cat -- "$KEY" > "$work/key"
latest="$(rclone lsf --files-only --include 'afterword-*.sql.zst.age' "$REMOTE_DIR/daily" | sort | tail -n 1)"
[[ -n "$latest" ]] || { echo "BŁĄD: brak kopii w $REMOTE_DIR/daily" >&2; exit 1; }
echo "Kopia z chmury: $latest"
rclone copyto "$REMOTE_DIR/daily/$latest" "$work/backup.age"
age -d -i "$work/key" "$work/backup.age" | zstd -dc > "$work/dump.sql"

docker run -d --name "$container" --network none -e MARIADB_ALLOW_EMPTY_ROOT_PASSWORD=1 \
  -e MARIADB_DATABASE=restore mariadb:11 >/dev/null
for _ in $(seq 60); do
  docker exec "$container" healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1 && break
  sleep 1
done
docker exec -i "$container" mariadb -uroot restore < "$work/dump.sql"

# Ten sam skrypt po obu stronach: tabela, liczba wierszy, suma kontrolna.
cat > "$work/summary.sh" <<'SQL'
q() { mariadb -N -B "$@"; }
for t in $(q -e "SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() ORDER BY 1"); do
  echo "$t $(q -e "SELECT COUNT(*) FROM \`$t\`") $(q -e "CHECKSUM TABLE \`$t\`" | cut -f2)"
done
SQL
{ echo 'mariadb() { command mariadb -uroot restore "$@"; }'; cat "$work/summary.sh"; } |
  docker exec -i "$container" sh > "$work/restored.txt"
{ echo 'export MYSQL_PWD="$MARIADB_PASSWORD"; mariadb() { command mariadb -u"$MARIADB_USER" "$MARIADB_DATABASE" "$@"; }'; cat "$work/summary.sh"; } |
  ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=20 "$SSH_TARGET" "docker exec -i $DB_CONTAINER sh" > "$work/production.txt"

[[ -s "$work/restored.txt" ]] || { echo "BŁĄD: odtworzona baza jest pusta" >&2; exit 1; }
echo "tabela | wiersze | suma kontrolna (odtworzona baza)"
cat "$work/restored.txt"
if diff "$work/production.txt" "$work/restored.txt"; then
  echo "OK: odtworzona baza jest zgodna z produkcją"
else
  echo "RÓŻNICE (< produkcja, > kopia): sprawdź, czy ktoś nie zmienił danych po zrobieniu kopii" >&2
  exit 1
fi
