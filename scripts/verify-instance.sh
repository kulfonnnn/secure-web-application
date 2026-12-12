#!/bin/bash
# Testy z instancji EC2 (rozdz. 17). Uruchamiac przez sudo.
#   tests                  - brak Internetu, uprawnienia roli, sekrety w konfiguracji kontenera
#   backup <dr> <pitr>     - porownanie bazy oryginalnej z dwiema bazami przywroconymi
set -uo pipefail
MODE=${1:-tests}
set -a; source /etc/bsiaw/instance.env; set +a
export AWS_DEFAULT_REGION="$AWS_REGION"

pass() { echo "PASS  $1  $2"; }
fail() { echo "FAIL  $1  $2"; }

run_tests() {
  local out code
  # S2a - brak wyjscia do Internetu
  curl -s -m 5 -o /dev/null https://example.com; code=$?
  if [ $code -eq 28 ]; then pass S2a "Internet niedostepny (timeout)"; else fail S2a "Internet: kod curl $code"; fi

  # S2b - dozwolone operacje roli
  local account=${DEPLOY_BUCKET##*-}
  local config attachments secret
  config=$(aws s3 cp "s3://$DEPLOY_BUCKET/config/app.env" - | tr -d '\r')  # plik moze miec konce linii Windows
  attachments=$(sed -n 's/^AWS_STORAGE_BUCKET_NAME=//p' <<<"$config")
  secret=$(sed -n 's/^APP_SECRET_ID=//p' <<<"$config")
  if [ -n "$attachments" ] && aws s3 ls "s3://$attachments" >/dev/null 2>&1; then
    pass S2b "odczyt bucketa zalacznikow"; else fail S2b "odczyt bucketa zalacznikow"; fi
  # Pobierany jest tylko ARN, wartosc sekretu nie jest wypisywana
  if [ -n "$secret" ] && aws secretsmanager get-secret-value --secret-id "$secret" --query ARN --output text >/dev/null 2>&1; then
    pass S2b "odczyt sekretu aplikacji"; else fail S2b "odczyt sekretu aplikacji"; fi

  # S2c - operacje zabronione, oczekiwane AccessDenied
  denied() {
    local name=$1; shift
    if out=$("$@" 2>&1 </dev/null); then fail S2c "$name: operacja sie powiodla"
    elif grep -q "AccessDenied" <<<"$out"; then pass S2c "$name: AccessDenied"
    else fail S2c "$name: ${out##*$'\n'}"; fi
  }
  denied "zapis do bucketa deploy" aws s3api put-object --bucket "$DEPLOY_BUCKET" --key tests/denied.txt
  denied "odczyt stanu Terraforma" aws s3api list-objects-v2 --bucket "bsiaw-tfstate-$account" --max-keys 1
  denied "odczyt logow ALB" aws s3api list-objects-v2 --bucket "bsiaw-alb-logs-$account" --max-keys 1
  denied "lista sekretow" aws secretsmanager list-secrets

  # S2d - kontener: brak sekretow w konfiguracji, proces bez roota
  if out=$(docker inspect web --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null); then
    echo "Zmienne w konfiguracji kontenera: $(cut -d= -f1 <<<"$out" | xargs)"
    if grep -qE '^(DB_PASSWORD|DJANGO_SECRET_KEY|REDIS_URL|REDIS_PASSWORD)=' <<<"$out"; then
      fail S2d "sekrety widoczne w docker inspect"; else pass S2d "brak sekretow w docker inspect"; fi
  else fail S2d "brak kontenera web"; fi
  out=$(docker exec web id -u 2>/dev/null)
  if [ "$out" = "10001" ]; then pass S2d "proces aplikacji bez roota (uid 10001)"; else fail S2d "uid procesu: ${out:-brak}"; fi
}

# Zapytanie do wskazanej bazy: ten sam obraz, sekret i TLS, zmienia sie tylko DB_HOST
QUERY='
import hashlib
from django.contrib.auth import get_user_model
from forum.models import Post, Topic
U = get_user_model()
h = hashlib.sha256()
for p in Post.objects.order_by("pk").values_list("pk", "content"): h.update(repr(p).encode())
print("DANE", "uzytkownicy=%d tematy=%d posty=%d skrot=%s" % (U.objects.count(), Topic.objects.count(), Post.objects.count(), h.hexdigest()[:12]))
print("MARKER", U.objects.filter(username="pitr-marker").exists())
'
query() {
  docker run --rm ${1:+-e DB_HOST="$1"} -e AWS_REGION -e APP_CONFIG_URI="s3://$DEPLOY_BUCKET/config/app.env" \
    -v /var/log/bsiaw:/var/log/bsiaw "$IMAGE" python manage.py shell --no-imports -c "$QUERY" 2>&1 </dev/null
}
field() { sed -n "s/^$1 //p" <<<"$2"; }

run_backup() {
  local dr=${1:-} pitr=${2:-} o d p
  if [ -z "$dr" ] || [ -z "$pitr" ]; then echo "Uzycie: backup <adres DR> <adres PITR>"; exit 1; fi
  IMAGE=$(docker inspect web --format '{{.Config.Image}}') || exit 1
  o=$(query ""); d=$(query "$dr"); p=$(query "$pitr")
  for r in "$o" "$d" "$p"; do
    if [ -z "$(field DANE "$r")" ]; then echo "BLAD zapytania do bazy:"; tail -n 5 <<<"$r"; exit 1; fi
  done
  echo "Oryginal:        $(field DANE "$o")  pitr-marker: $(field MARKER "$o")"
  echo "DR (snapshot):   $(field DANE "$d")  pitr-marker: $(field MARKER "$d")"
  echo "PITR (chwila t0): $(field DANE "$p")  pitr-marker: $(field MARKER "$p")"
  if [ "$(field DANE "$o")" = "$(field DANE "$d")" ]; then
    pass K2 "dane ze snapshotu zgodne z oryginalem"; else fail K2 "dane ze snapshotu rozne od oryginalu"; fi
  if [ "$(field MARKER "$o")" = "True" ] && [ "$(field MARKER "$p")" = "False" ]; then
    pass K3 "baza z chwili t0 nie zawiera znacznika"; else fail K3 "znacznik niezgodny z oczekiwaniem"; fi
}

case "$MODE" in
  tests) run_tests ;;
  backup) run_backup "${2:-}" "${3:-}" ;;
  *) echo "Uzycie: tests | backup <adres DR> <adres PITR>"; exit 1 ;;
esac
