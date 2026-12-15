#!/usr/bin/env bash
# strata-qwen4-xtx: test een zwaardere engram-tabel (Q8_0 i.p.v. IQ4_NL) naast de Q4_K_M-experts.
#   xq4-engram.sh            download (21,8 GB), bench ervoor, omzetten, herstarten, bench erna
#   xq4-engram.sh --back     terug naar de originele tabel (schijf 2 van de quant) en herstarten
#   xq4-engram.sh --status   welke tabel staat er nu
# Alleen model.json (ple_gguf) verandert. Mislukt het laden, dan zet het script zelf de oude tabel terug.
# Een nieuwe install of update via de bootstrap schrijft model.json opnieuw: draai dit dan nog een keer.
. "$(dirname "$(readlink -f "$0")")/xq4-lib.sh"
need_root
MJ="$MODEL_DIR/model.json"; ORIG="$MODEL_DIR/model.json.ple-orig"
[ -f "$MJ" ] || die "$MJ ontbreekt: is het model geïnstalleerd?"

cur() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["ple_gguf"])' "$MJ"; }
setple() {   # setple <pad>: schrijft ple_gguf in model.json, de rest blijft staan
  python3 - "$MJ" "$1" <<'PY'
import json, sys
p, new = sys.argv[1], sys.argv[2]
d = json.load(open(p, encoding="utf-8")); d["ple_gguf"] = new
open(p + ".tmp", "w", encoding="utf-8").write(json.dumps(d, indent=1) + "\n")
PY
  mv "$MJ.tmp" "$MJ"
}
apply_and_check() {   # herschrijft het run-config, herstart, wacht op laden + korte vraag
  apply_config
  systemctl restart "$SERVICE"
  wait_loaded "$UPDATE_SMOKE_TIMEOUT" && smoke_test
}
restore() {
  [ -f "$ORIG" ] || die "geen back-up ($ORIG): er is niets om naar terug te zetten"
  cp -f "$ORIG" "$MJ"
  apply_and_check && ok "originele tabel terug: $(cur)" || die "service niet gezond na terugzetten: journalctl -u $SERVICE -n 100"
}

case "${1:-}" in
  --status) echo "ple_gguf: $(cur)"; ls -l "$(cur)" | awk '{print "grootte: " int($5/1048576) " MiB"}'; exit 0 ;;
  --back) restore; exit 0 ;;
  "") ;;
  *) die "onbekende optie $1" ;;
esac

say "1/5 schijfruimte"
free_gb=$(df -BG --output=avail "$DATA_DIR" | tail -1 | tr -dc '0-9')
[ "${free_gb:-0}" -ge 30 ] || die "minder dan 30 GB vrij op $DATA_DIR (nu ${free_gb:-0} GB)"
ok "${free_gb} GB vrij"

say "2/5 Q8_0-engram downloaden (21,8 GB; hervat als het afbreekt)"
NAME=$(user_run python - "$MODEL_REPO" "$MODEL_DIR" <<'PY'
import os, sys
os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
import huggingface_hub as hf
repo, model = sys.argv[1], sys.argv[2]
files = [f for f in hf.HfApi().list_repo_files(repo) if f.startswith("engram/") and "Q8_0" in f and not f.endswith((".md", ".py"))]
if len(files) != 1:
    sys.exit("verwacht precies een Q8_0-bestand in engram/, gevonden: %r" % files)
print(hf.hf_hub_download(repo, files[0], local_dir=model))
PY
) || die "download mislukte"
Q8=$(printf '%s\n' "$NAME" | tail -1)
[ -f "$Q8" ] || die "bestand niet gevonden: $Q8"
[ "$(head -c4 "$Q8")" = "GGUF" ] || die "$Q8 is geen GGUF-bestand"
ok "$Q8 ($(( $(stat -c %s "$Q8") / 1048576 )) MiB)"

say "3/5 bench ervoor (huidige tabel: $(cur))"
systemctl is-active -q "$SERVICE" || die "$SERVICE draait niet"
[ -f "$ORIG" ] || cp -f "$MJ" "$ORIG"
"$XQ4_DIR/bin/xq4-bench.sh" --sizes 4k,16k --runs 3 | tee /tmp/engram-voor.txt

say "4/5 omzetten naar Q8_0 en herstarten"
setple "$Q8"
if ! apply_and_check; then
  warn "laden of testvraag mislukt met de Q8_0-tabel: de laatste regels van het journal:"
  journalctl -u "$SERVICE" -n 25 --no-pager | sed 's/^/    /' >&2
  warn "oude tabel wordt teruggezet"
  restore
  die "de Q8_0-tabel werkt niet met deze engine; alles staat weer zoals het was"
fi
ok "service draait met $(cur)"

say "5/5 bench erna"
"$XQ4_DIR/bin/xq4-bench.sh" --sizes 4k,16k --runs 3 | tee /tmp/engram-na.txt
echo; say "vergelijk: /tmp/engram-voor.txt (IQ4_NL) en /tmp/engram-na.txt (Q8_0)"
echo "Terugzetten: $XQ4_DIR/bin/xq4-engram.sh --back"
