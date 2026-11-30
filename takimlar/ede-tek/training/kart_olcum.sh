#!/usr/bin/env bash
# Kartta (T3-GEM-O1) tek seferde: ortam bilgisi, jüri akışı (kontrol.py + calistir.py),
# TIDL ve yalnız-CPU ölçümleri, bellek ve (varsa) TI perf_stats kaydı.
# Uzaktan erişim oturumu kısa olduğu için her şey bu betikte; bir adım hata verse de sonrakilere geçer.
#
# Kullanım (repo kök dizininde, model/ altında model.onnx ve tidl_8bit/ hazırken):
#   sudo bash takimlar/ede-tek/training/kart_olcum.sh
# Çıktı: ~/ede-tek-kart-<tarih>/ klasörü ve aynı adlı .tgz arşivi. Sonunda kısa özet basılır.
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TAKIM="$REPO/takimlar/ede-tek"
EV="${SUDO_USER:+$(getent passwd "$SUDO_USER" | cut -d: -f6)}"
EV="${EV:-$HOME}"
CIKTI="$EV/ede-tek-kart-$(date +%Y%m%d-%H%M)"
mkdir -p "$CIKTI"
exec > >(tee -a "$CIKTI/oturum.log") 2>&1

baslik() { echo; echo "==================== $* ($(date +%H:%M:%S)) ===================="; }

baslik "0. Ön koşullar"
[ "$(id -u)" = 0 ] || echo "UYARI: root değil; TIDL hızlandırıcısı root ister (sudo ile çalıştırın)."
for f in model/model.onnx model/tidl_8bit/subgraph_0_tidl_net.bin model/esik.json; do
    if [ -f "$TAKIM/$f" ]; then echo "var: $f ($(du -h "$TAKIM/$f" | cut -f1))"
    else echo "EKSİK: $f  -> model dosyaları karta aktarılmadan ölçüm anlamsız"; fi
done
(cd "$TAKIM" && sha256sum model/model.onnx model/tidl_8bit/* 2>/dev/null) | tee "$CIKTI/model_sha256.txt"

baslik "1. Sistem ve Edge AI ortamı"
{
    date; uname -a; cat /etc/os-release 2>/dev/null | grep -E '^(PRETTY_NAME|VERSION)='
    echo "python3: $(python3 --version 2>&1)"; echo "çekirdek sayısı: $(nproc)"; free -m
    df -h "$REPO" | tail -1
    grep -E '^overlays=' /boot/uEnv.txt 2>/dev/null || echo "uEnv.txt overlays satırı okunamadı"
    dpkg -l 2>/dev/null | grep -iE 'edgeai|tidl|onnxruntime|tflite' | awk '{print $2, $3}'
    ls /opt 2>/dev/null
} | tee "$CIKTI/sistem.txt"
if [ -f /opt/t3-edgeai-env ]; then
    # shellcheck disable=SC1091
    source /opt/t3-edgeai-env && echo "/opt/t3-edgeai-env yüklendi"
else
    echo "UYARI: /opt/t3-edgeai-env yok"
fi
python3 - <<'EOF' 2>&1 | tee "$CIKTI/onnxruntime.txt"
import onnxruntime as ort, numpy, sys
print("onnxruntime", ort.__version__, "| numpy", numpy.__version__, "| python", sys.version.split()[0])
print("sağlayıcılar:", ort.get_available_providers())
try:
    import PIL; print("Pillow", PIL.__version__)
except Exception as e:
    print("Pillow yok:", e)
EOF
env | grep -iE 'tidl|edgeai|soc' | sort | tee -a "$CIKTI/sistem.txt"

baslik "2. kontrol.py (şablon uygunluğu)"
(cd "$REPO" && python3 olcum/kontrol.py --takim ede-tek) 2>&1 | tee "$CIKTI/kontrol.log"

baslik "3. calistir.py (jürinin akışı: kurulum + internetsiz değerlendirme)"
# --sakla: calistir.py'nin kurduğu sanal ortam (Pillow dahil) aşağıdaki doğrudan ölçümlerde kullanılır
(cd "$REPO" && python3 olcum/calistir.py --takim ede-tek --cikti "$CIKTI/calistir" --sakla) 2>&1 \
    | tee "$CIKTI/calistir_konsol.log"
VENV="$CIKTI/calistir/.calisma/ede-tek/venv"
if [ -x "$VENV/bin/python3" ]; then YOL="$VENV/bin:$PATH"; echo "doğrudan ölçümler için sanal ortam: $VENV"
else YOL="$PATH"; echo "UYARI: sanal ortam yok, sistem python3 kullanılacak (Pillow eksikse ölçümler hata verir)"; fi

# Doğrudan ölçümler: aynı degerlendir.sh, peak RAM (ru_maxrss) ile birlikte
olc() {  # $1 = ad, sonrası ortam değişkenleri
    local ad="$1"; shift
    (cd "$TAKIM" && env PATH="$YOL" "$@" TEST_SETI="$TAKIM/test-seti" CIKTI_DIZINI="$CIKTI/$ad" \
        python3 - <<'EOF'
import resource, subprocess, sys, time
t = time.time()
r = subprocess.run(["bash", "degerlendir.sh"])
kb = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
print(f"çıkış kodu {r.returncode} | süre {time.time() - t:.1f} sn | en yüksek RAM {kb / 1024:.0f} MB")
EOF
    ) 2>&1 | tee "$CIKTI/$ad.log"
}

baslik "4. TIDL 8 bit, tam test seti (perf_stats arka planda)"
PERF=""
for p in /opt/edgeai-gst-apps/scripts/perf_stats/build/bin/perf_stats \
         /opt/edgeai-gst-apps/scripts/perf_stats/bin/perf_stats "$(command -v perf_stats 2>/dev/null)"; do
    [ -n "$p" ] && [ -x "$p" ] && PERF="$p" && break
done
[ -z "$PERF" ] && PERF="$(find /opt -maxdepth 6 -name perf_stats -type f -perm -u+x 2>/dev/null | head -1)"
if [ -n "$PERF" ]; then
    echo "perf_stats: $PERF"
    timeout 60 "$PERF" > "$CIKTI/perf_stats.log" 2>&1 &
    PERF_PID=$!
else
    echo "perf_stats bulunamadı; yalnız vmstat kaydı alınacak"
fi
vmstat 1 60 > "$CIKTI/vmstat.log" 2>&1 &
VM_PID=$!
olc tidl_8bit
[ -n "${PERF_PID:-}" ] && kill "$PERF_PID" 2>/dev/null
kill "$VM_PID" 2>/dev/null

baslik "5. Yalnız CPU (Arm), 20 görüntü — hızlandırıcı kazancını göstermek için"
olc yalniz_cpu YALNIZ_CPU=1 ORNEK_SINIRI=20

baslik "6. TIDL tekrar (kararlılık), 20 görüntü"
olc tidl_8bit_tekrar ORNEK_SINIRI=20

baslik "7. Arşiv ve özet"
tar -czf "$CIKTI.tgz" --exclude=.calisma -C "$(dirname "$CIKTI")" "$(basename "$CIKTI")" 2>/dev/null \
    && echo "arşiv: $CIKTI.tgz ($(du -h "$CIKTI.tgz" | cut -f1))"
rm -rf "$CIKTI/calistir/.calisma"   # sanal ortam ve model kopyası: ortak kartta yer kaplamasın
[ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER" "$CIKTI" "$CIKTI.tgz" 2>/dev/null
for ad in tidl_8bit yalniz_cpu tidl_8bit_tekrar; do
    echo "--- $ad/sonuc.json"; cat "$CIKTI/$ad/sonuc.json" 2>/dev/null || echo "(yok)"
done
echo "--- calistir ozet.csv"; cat "$CIKTI"/calistir/ozet.csv 2>/dev/null || echo "(yok)"
echo
echo "Arşivi bilgisayara almak mümkün değilse aşağıdaki iki satır arasını kopyalayın (TIDL skorları):"
echo "----- TAHMINLER BASI -----"; cat "$CIKTI/tidl_8bit/tahminler.csv" 2>/dev/null; echo "----- TAHMINLER SONU -----"
