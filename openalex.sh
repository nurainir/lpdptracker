#!/bin/bash
# =============================================================================
# Script   : openalex.sh
# Deskripsi: Cari afiliasi peneliti lewat OpenAlex (gratis, alternatif scholar.sh)
#            - berdasarkan ORCID (gratis, akurat)
#            - berdasarkan nama (berbayar kecil, hasil TIDAK PASTI)
#            - batch dari first_author_affiliations.csv (hanya baris ber-ORCID)
# API      : https://api.openalex.org/authors
# API key  : argumen terakhir (seperti scholar.sh), env OPENALEX_API_KEY,
#            atau file .env di folder skrip; opsional, dikirim via header
#            Authorization: Bearer
#            OPENALEX_MAILTO  (opsional, dikirim sebagai parameter mailto)
# Dependensi: curl, jq
# =============================================================================
set -uo pipefail

API="https://api.openalex.org"
OUTPUT_CSV="openalex_affiliations.csv"
ORCID_RE='[0-9]{4}-[0-9]{4}-[0-9]{4}-[0-9]{3}[0-9X]'
# --- Baca .env di folder skrip (hanya OPENALEX_API_KEY & OPENALEX_MAILTO).
# Tidak di-source (tidak mengeksekusi kode); env yang sudah ada tidak ditimpa.
ENV_FILE="$(dirname "$0")/.env"
if [ -f "$ENV_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?(OPENALEX_API_KEY|OPENALEX_MAILTO)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            name="${BASH_REMATCH[2]}"
            val="${BASH_REMATCH[3]%$'\r'}"
            val="${val%"${val##*[![:space:]]}"}"
            [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
            [ -z "${!name:-}" ] && printf -v "$name" '%s' "$val"
        fi
    done <"$ENV_FILE"
fi

API_KEY="${OPENALEX_API_KEY:-}"
MAILTO="${OPENALEX_MAILTO:-}"
DELAY="0.15"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

TMP_DIR=$(mktemp -d) || exit 1
trap 'rm -rf -- "$TMP_DIR"' EXIT
HTTP_CODE=0
REMAINING=""

usage() {
    cat <<USAGE
Penggunaan:
  $0 <ORCID> [API_KEY]              Cari berdasarkan ORCID (0000-0002-1321-4564 atau URL orcid.org)
  $0 "Nama Penulis" [API_KEY]       Cari berdasarkan nama (maks 5 kandidat, TIDAK PASTI)
  $0 --csv <file.csv> [API_KEY]     Batch: baca ORCID dari CSV lpdp.sh -> ${OUTPUT_CSV}
  $0 -h | --help                    Tampilkan bantuan

API_KEY opsional (kuota lebih besar). Bisa juga lewat env OPENALEX_API_KEY
atau file .env (lihat .env.example) di folder skrip. Urutan: argumen > env > .env.
Env opsional lain: OPENALEX_MAILTO
USAGE
}

check_dependencies() {
    local missing=0 cmd
    for cmd in curl jq; do
        if ! command -v "$cmd" &>/dev/null; then
            echo -e "${RED}[ERROR] Perintah '$cmd' tidak ditemukan. Silakan install terlebih dahulu.${NC}" >&2
            missing=1
        fi
    done
    [ "$missing" -eq 1 ] && exit 1
}

# --- Fungsi: panggil API. Argumen: path [param=nilai ...]
# Hasil: HTTP_CODE, body di $TMP_DIR/body, REMAINING (sisa budget USD, jika ada).
# API key dikirim lewat header Authorization (bukan di URL) dan lewat file
# config curl via stdin (-K -), sehingga tidak tampil di daftar proses
# maupun di pesan error.
api_get() {
    local path="$1"
    shift
    local args=() p
    for p in "$@"; do args+=(--data-urlencode "$p"); done
    [ -n "$MAILTO" ] && args+=(--data-urlencode "mailto=$MAILTO")

    local cfg=""
    [ -n "$API_KEY" ] && cfg=$(printf 'header = "Authorization: Bearer %s"' "$API_KEY")

    HTTP_CODE=$(printf '%s\n' "$cfg" | curl -sS -G --max-time 30 -A "lpdptracker/1.0" \
        -K - -D "$TMP_DIR/hdr" -o "$TMP_DIR/body" -w '%{http_code}' \
        "${args[@]}" "${API}/${path}" 2>"$TMP_DIR/err") || HTTP_CODE=0

    local r
    r=$(grep -i '^x-ratelimit-remaining-usd:' "$TMP_DIR/hdr" 2>/dev/null | tr -d '\r' | awk '{print $2}')
    [ -n "$r" ] && REMAINING="$r"
    sleep "$DELAY"
}

# --- Validasi checksum ORCID (ISO 7064 MOD 11-2). Contoh: 0000-0000-0000-0000 tidak valid.
valid_orcid() {
    local digits="${1//-/}" total=0 i check
    for ((i = 0; i < 15; i++)); do total=$(((total + ${digits:i:1}) * 2)); done
    check=$(((12 - total % 11) % 11))
    [ "$check" -eq 10 ] && check="X"
    [ "${digits:15:1}" = "$check" ]
}

# --- Normalisasi satu objek author OpenAlex menjadi ringkasan + flag turunan
JQ_NORM='
  {orcid: ((.orcid // "") | sub("https://orcid.org/"; "")),
   id: ((.id // "") | sub("https://openalex.org/"; "")),
   nama: (.display_name // ""),
   terakhir: [(.last_known_institutions // [])[] | {n: .display_name, c: (.country_code // "?")}],
   riwayat: ([(.affiliations // [])[]
              | {n: .institution.display_name, c: (.institution.country_code // "?"),
                 a: ((.years // []) | min // 0), b: ((.years // []) | max // 0)}] | sort_by(-.b))}
  | . + {luar: any(.riwayat[]; .c != "ID" and .c != "?"),
         idn:  any(.terakhir[]; .c == "ID")}
  | . + {rw: ([.riwayat[] | "\(.n) (\(.c)) " + (if .a == .b then "\(.a)" else "\(.a)-\(.b)" end)] | join("; ")),
         tn: ([.terakhir[].n] | join("; ")), tc: ([.terakhir[].c] | join("; "))}'

print_author() { # stdin: objek author yang sudah dinormalisasi
    jq -r '
      "\u001b[1m\(.nama)\u001b[0m",
      "  ORCID        : \(if .orcid == "" then "-" else .orcid end)",
      "  OpenAlex ID  : \(.id)",
      "  Institusi terakhir:",
      (if (.terakhir | length) == 0 then "    - (tidak ada data)" else .terakhir[] | "    - \(.n) [\(.c)]" end),
      "  Riwayat afiliasi (terbaru dulu):",
      (if (.riwayat | length) == 0 then "    - (tidak ada data)"
       else .riwayat[] | "    - \(.n) [\(.c)] \(if .a == .b then "\(.a)" else "\(.a)-\(.b)" end)" end),
      "  pernah_luar_negeri    : \(.luar)  (ada afiliasi publikasi di negara selain ID)",
      "  terakhir_di_indonesia : \(.idn)  (institusi terakhir tercatat di ID)"'
}

disclaimer() {
    echo -e "${YELLOW}Catatan: ini pengamatan afiliasi pada publikasi, BUKAN tempat tinggal/domisili.${NC}"
}

show_budget() {
    [ -n "$REMAINING" ] && echo -e "${CYAN}[INFO] Sisa budget OpenAlex hari ini: \$${REMAINING}${NC}"
    return 0
}

http_error() {
    if [ "$HTTP_CODE" = "429" ]; then
        echo -e "${RED}[ERROR] Budget harian OpenAlex habis (HTTP 429). Coba lagi setelah 00:00 UTC.${NC}" >&2
    else
        local detail
        detail=$(jq -r '.message // .error // empty' "$TMP_DIR/body" 2>/dev/null | head -c 200)
        [ -z "$detail" ] && detail=$(head -c 200 "$TMP_DIR/err")
        [ "$HTTP_CODE" = "401" ] && detail="API key tidak valid, cek API key (key gratis: https://openalex.org/settings/api-key)"
        echo -e "${RED}[ERROR] HTTP ${HTTP_CODE}: ${detail}${NC}" >&2
    fi
}

# --- Mode: ORCID tunggal
lookup_orcid() {
    local orcid="$1"
    echo -e "${CYAN}[INFO] Mencari ORCID ${orcid} (gratis)...${NC}"
    api_get "authors/https://orcid.org/${orcid}"
    case "$HTTP_CODE" in
        200) jq "$JQ_NORM" "$TMP_DIR/body" | print_author ;;
        404) echo -e "${YELLOW}ORCID ${orcid} tidak ditemukan di OpenAlex (not_found).${NC}"; return 1 ;;
        *)   http_error; return 1 ;;
    esac
    disclaimer
    show_budget
}

# --- Mode: pencarian nama
search_name() {
    local name="$1" n i
    echo -e "${CYAN}[INFO] Mencari nama \"${name}\" (biaya ~\$0.001)...${NC}"
    api_get "authors" "search=${name}" "per_page=5"
    [ "$HTTP_CODE" = "200" ] || { http_error; return 1; }

    n=$(jq '.results | length' "$TMP_DIR/body" 2>/dev/null) || n=""
    [[ "$n" =~ ^[0-9]+$ ]] || { echo -e "${RED}[ERROR] Respons API tidak valid.${NC}" >&2; return 1; }
    echo -e "${YELLOW}HASIL TIDAK PASTI (uncertain): kecocokan nama != orang yang sama. Verifikasi manual.${NC}"
    if [ "$n" -eq 0 ]; then
        echo "Tidak ada kandidat."
    fi
    for ((i = 0; i < n; i++)); do
        echo -e "${BOLD}${CYAN}--- Kandidat $((i + 1))/${n} ---${NC}"
        jq ".results[$i] | ${JQ_NORM}" "$TMP_DIR/body" | print_author
    done
    disclaimer
    show_budget
}

# --- Mode: batch CSV
batch_csv() {
    local file="$1" total skipped count orcid
    local done_n=0 found=0 nf=0 err=0 stopped=0
    [ -f "$file" ] || { echo -e "${RED}[ERROR] File '$file' tidak ditemukan.${NC}" >&2; return 1; }

    # Jangan parse berdasarkan kolom (CSV sumber bisa memiliki tanda kutip rusak).
    total=$(tail -n +2 "$file" | grep -c .)
    skipped=$(tail -n +2 "$file" | grep -Evc "$ORCID_RE")
    local invalid=0
    : >"$TMP_DIR/orcids"
    while read -r orcid; do
        if valid_orcid "$orcid"; then echo "$orcid" >>"$TMP_DIR/orcids"; else invalid=$((invalid + 1)); fi
    done < <(grep -Eo "$ORCID_RE" "$file" | sort -u)
    count=$(wc -l <"$TMP_DIR/orcids")
    echo -e "${CYAN}[INFO] ${total} baris data, ${count} ORCID unik, ${skipped} baris dilewati (tanpa ORCID; mode batch tidak mencari berdasarkan nama).${NC}"
    [ "$invalid" -gt 0 ] && echo -e "${YELLOW}[WARN] ${invalid} ORCID dengan checksum tidak valid dilewati.${NC}"

    echo '"orcid","openalex_id","nama","institusi_terakhir","negara_terakhir","riwayat_afiliasi","pernah_luar_negeri","terakhir_di_indonesia","status"' >"$OUTPUT_CSV"
    while read -r orcid; do
        api_get "authors/https://orcid.org/${orcid}"
        case "$HTTP_CODE" in
            200)
                jq -r "${JQ_NORM} | [.orcid, .id, .nama, .tn, .tc, .rw, .luar, .idn, \"found\"] | @csv" "$TMP_DIR/body" >>"$OUTPUT_CSV"
                found=$((found + 1))
                ;;
            404)
                jq -nr --arg o "$orcid" '[$o, "", "", "", "", "", "", "", "not_found"] | @csv' >>"$OUTPUT_CSV"
                nf=$((nf + 1))
                ;;
            401 | 429)
                http_error
                stopped="$HTTP_CODE"
                break
                ;;
            *)
                jq -nr --arg o "$orcid" '[$o, "", "", "", "", "", "", "", "error"] | @csv' >>"$OUTPUT_CSV"
                err=$((err + 1))
                ;;
        esac
        done_n=$((done_n + 1))
        echo "  [${done_n}/${count}] ${orcid} -> HTTP ${HTTP_CODE}"
    done <"$TMP_DIR/orcids"

    echo -e "${GREEN}[SELESAI] diproses ${done_n}/${count}: found=${found}, not_found=${nf}, error=${err}. Output: ${OUTPUT_CSV}${NC}"
    [ "$stopped" = "429" ] && echo -e "${YELLOW}Batch belum lengkap; jalankan ulang setelah 00:00 UTC atau gunakan API key.${NC}"
    disclaimer
    show_budget
}

# --- API key: argumen CLI (jika ada) mengalahkan env OPENALEX_API_KEY
set_api_key() {
    [ -n "$1" ] && API_KEY="$1"
    [ -n "$API_KEY" ] && DELAY="0.05"
    return 0
}

main() {
    check_dependencies
    case "${1:-}" in
        "" | -h | --help) usage ;;
        --csv)
            [ $# -ge 2 ] || { usage; exit 1; }
            set_api_key "${3:-}"
            batch_csv "$2"
            ;;
        *)
            set_api_key "${2:-}"
            local orcid
            orcid=$(printf '%s' "$1" | sed -E 's#^https?://orcid\.org/##')
            if [[ "$orcid" =~ ^${ORCID_RE}$ ]]; then
                valid_orcid "$orcid" || { echo -e "${RED}[ERROR] ORCID ${orcid} tidak valid (checksum salah).${NC}" >&2; exit 1; }
                lookup_orcid "$orcid"
            else
                search_name "$1"
            fi
            ;;
    esac
}

main "$@"
