#!/usr/bin/env bash
# =====================================================================
# Pengujian Lighthouse di GitHub Actions: SSR konvensional vs SSR berbasis RSC
# Konfigurasi sama dengan pengujian lokal:
#   Lighthouse 12.8.2, simulate, mobile, CPU 4x, headless, --save-assets
# Alur:
#   1. Catat spesifikasi mesin (mesin.txt)
#   2. Audit pemanasan setiap URL (dibuang) -> benchmarkIndex acuan (median)
#   3. Run RUN_AWAL..RUN_AKHIR, urutan selang-seling (ganjil RSC dulu, genap SSR dulu)
#   4. Audit diulang sekali jika: Lighthouse gagal (runtimeError / tanpa metrik)
#      atau benchmarkIndex < acuan x BATAS_RASIO. Hasil yang ditolak disimpan
#      sebagai *.json.ditolak (tidak terbaca skrip ekstraksi).
#   5. Log: urutan_pengujian.csv
# =====================================================================
set -uo pipefail

RUN_AWAL="${RUN_AWAL:-1}"
RUN_AKHIR="${RUN_AKHIR:-10}"
JEDA="${JEDA:-90}"
BATAS_RASIO="${BATAS_RASIO:-0.85}"
OUT="${OUT:-hasil}"
LIGHTHOUSE="${LIGHTHOUSE:-lighthouse}"

RSC="https://rsc.beritauptodate.my.id"
SSR="https://ssr.beritauptodate.my.id"
IFS=',' read -r -a HALAMAN <<< "${HALAMAN_PILIH:-beranda,kategori,berita}"
declare -A PATHS=(
  [beranda]="/"
  [kategori]="/kategori/nasional"
  [berita]="/berita/prabowo-akan-gelar-rapat-bahas-pendidikan-gratis-sd-kuliah-hari-ini"
)

mkdir -p "$OUT" "$OUT/pemanasan"
LOG="$OUT/urutan_pengujian.csv"
[ -f "$LOG" ] || echo "run,halaman,urutan_ke,arsitektur,mulai_utc,benchmark_index,load_avg_1m,percobaan,status,keterangan" > "$LOG"

host_of() { if [ "$1" = "rsc" ]; then echo "$RSC"; else echo "$SSR"; fi; }

audit() {  # audit URL OUTPUT [--save-assets]
  "$LIGHTHOUSE" "$1" \
    --only-categories=performance \
    --form-factor=mobile \
    --throttling-method=simulate \
    --throttling.cpuSlowdownMultiplier=4 \
    ${3:-} \
    --output=json --output-path="$2" \
    --chrome-flags="--headless=new --no-sandbox" \
    --quiet
  [ -s "$2" ]
}

# Laporan sah: tanpa runtimeError dan audit metrics berisi data
cek_laporan() {
  jq -e '(.runtimeError == null) and ((.audits.metrics.details.items // []) | length > 0)' "$1" >/dev/null 2>&1
}
err_of() { jq -r '(.runtimeError.code // "TANPA_METRIK") + " " + ((.runtimeError.message // "") | .[0:80] | gsub("[,\n]"; " "))' "$1" 2>/dev/null || echo "TIDAK_TERBACA"; }

bi_of() { jq -r '.environment.benchmarkIndex // 0' "$1" 2>/dev/null || echo 0; }
load1() { cut -d' ' -f1 /proc/loadavg; }

# ---------- 1. spesifikasi mesin ----------
{
  echo "Waktu mulai (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')"
  echo "Runner: ${RUNNER_NAME:-lokal}  OS: $(. /etc/os-release && echo "$PRETTY_NAME")"
  echo "CPU: $(lscpu | sed -n 's/^Model name:[[:space:]]*//p')"
  echo "vCPU: $(nproc)"
  echo "RAM: $(free -h | awk '/^Mem:/{print $2}')"
  echo "Chrome: $(${CHROME_PATH:-google-chrome} --version 2>/dev/null)"
  echo "Node: $(node --version)  Lighthouse: $("$LIGHTHOUSE" --version)"
  echo "Region IP publik: $(curl -s --max-time 10 https://ipinfo.io/json | jq -r '.city + ", " + .region + ", " + .country' 2>/dev/null)"
  echo "Ping RSC: $(curl -s -o /dev/null -w '%{time_connect}s connect, %{time_starttransfer}s TTFB' "$RSC/")"
  echo "Ping SSR: $(curl -s -o /dev/null -w '%{time_connect}s connect, %{time_starttransfer}s TTFB' "$SSR/")"
} | tee "$OUT/mesin.txt"

# ---------- 2. pemanasan ----------
BIS=()
for hal in "${HALAMAN[@]}"; do
  for ars in rsc ssr; do
    url="$(host_of "$ars")${PATHS[$hal]}"
    f="$OUT/pemanasan/pemanasan-$ars-$hal.json"
    echo "=== Pemanasan: $ars $hal ==="
    if audit "$url" "$f" && cek_laporan "$f"; then BIS+=("$(bi_of "$f")"); echo "  benchmarkIndex: ${BIS[-1]}"
    else echo "  PERINGATAN: pemanasan gagal ($(err_of "$f"))"; fi
    sleep 20
  done
done
ACUAN=$(printf '%s\n' "${BIS[@]:-0}" | sort -n | awk '{a[NR]=$1} END{ if(NR==0){print 0} else if(NR%2){print a[(NR+1)/2]} else {print (a[NR/2]+a[NR/2+1])/2} }')
BATAS=$(awk -v a="$ACUAN" -v r="$BATAS_RASIO" 'BEGIN{print a*r}')
echo "benchmarkIndex acuan: $ACUAN  -> batas minimal: $BATAS" | tee -a "$OUT/mesin.txt"

# ---------- 3. run pengujian ----------
for ((run=RUN_AWAL; run<=RUN_AKHIR; run++)); do
  if (( run % 2 == 1 )); then URUTAN=(rsc ssr); else URUTAN=(ssr rsc); fi
  echo; echo "##### Run $run (urutan: ${URUTAN[*]}) #####"
  for hal in "${HALAMAN[@]}"; do
    k=0
    for ars in "${URUTAN[@]}"; do
      k=$((k+1))
      url="$(host_of "$ars")${PATHS[$hal]}"
      f="$OUT/report-$ars-run-$run-hal-$hal.json"
      for coba in 1 2; do
        echo "=== Run $run: $ars $hal (percobaan $coba) ==="
        curl -s -o /dev/null --max-time 30 "$url"; sleep 5   # pemanasan HTML
        mulai=$(date -u '+%Y-%m-%d %H:%M:%S'); beban=$(load1)
        ket=""
        if ! audit "$url" "$f" --save-assets; then
          bi=0; status="gagal"; ket="berkas tidak terbentuk"
        elif ! cek_laporan "$f"; then
          bi=$(bi_of "$f"); status="gagal_lh"; ket=$(err_of "$f")
        else
          bi=$(bi_of "$f"); status="ok"
          if awk -v b="$bi" -v t="$BATAS" 'BEGIN{exit !(t>0 && b<t)}'; then status="bi_rendah"; ket="di bawah $BATAS"; fi
        fi
        echo "  benchmarkIndex: $bi  load: $beban  -> $status ${ket}"
        echo "$run,$hal,$k,$ars,$mulai,$bi,$beban,$coba,$status,$ket" >> "$LOG"
        sleep "$JEDA"
        [ "$status" = "ok" ] && break
        if (( coba == 1 )); then
          [ -f "$f" ] && mv -f "$f" "$f.ditolak"
          echo "  -> audit diulang"
        elif [ "$status" != "bi_rendah" ]; then
          # gagal dua kali: jangan tinggalkan laporan rusak sebagai data
          [ -f "$f" ] && mv -f "$f" "$f.ditolak"
          echo "  -> GAGAL dua kali, pasangan ini perlu diulang manual"
        else
          echo "  -> benchmarkIndex tetap rendah; hasil dipakai, ditandai di log"
        fi
      done
    done
  done
done

echo "Waktu selesai (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')" | tee -a "$OUT/mesin.txt"
echo "Status ringkas (semua percobaan):"; cut -d, -f9 "$LOG" | tail -n +2 | sort | uniq -c
echo "Laporan sah yang terkumpul: $(ls "$OUT"/report-*-run-*-hal-*.json 2>/dev/null | grep -v -e '\.trace\.' -e '\.devtoolslog\.' | wc -l)"
