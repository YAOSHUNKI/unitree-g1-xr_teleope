#!/usr/bin/env bash
# PiP (右下小窓) パッチを PC2 の teleimager に適用する
# 使い方: bash apply_pip_patch.sh [teleimager のフォルダ or xr_teleoperate のフォルダ]
#   未指定時は、実際に import される teleimager の場所を自動で使う
set -e
if [ -n "$1" ]; then
  if [ -f "$1/cam_config_server.yaml" ]; then ROOT="$1"; else ROOT="$1/teleop/teleimager"; fi
else
  ROOT="$(python3 -c 'import teleimager,os;print(os.path.normpath(os.path.join(os.path.dirname(teleimager.__file__),"..","..")))')"
fi
echo "[target] $ROOT"
cd "$ROOT"
PY=src/teleimager/image_server.py
YAML=cam_config_server.yaml

if grep -q "_overlay_pip" "$PY"; then
  echo "[skip] image_server.py は適用済み"
else
  cp "$PY" "$PY.bak_pip"
  patch -p1 -l <<'PATCH'
diff --git a/src/teleimager/image_server.py b/src/teleimager/image_server.py
index 5f9a10a..8404eac 100644
--- a/src/teleimager/image_server.py
+++ b/src/teleimager/image_server.py
@@ -1279,6 +1279,33 @@ class IsaacSimCamera(BaseCamera):
         self.multi_image_reader = None
         logger_mp.info(f"[IsaacSimCamera] Released {self._cam_topic}")
 # ========================================================
+# picture-in-picture (PiP) overlay
+# ========================================================
+def _overlay_pip(base_bgr: np.ndarray, sub_bgr: np.ndarray, binocular: bool,
+                 scale: float = 0.3, margin_x: int = 20, margin_y: int = 20,
+                 position: str = "bottom-right", border: int = 2) -> np.ndarray:
+    """Return a copy of base_bgr with sub_bgr drawn small in a corner.
+    For binocular (side-by-side) frames the overlay is drawn in each eye at the same spot."""
+    out = base_bgr.copy()
+    H, W = out.shape[:2]
+    eye_w = W // 2 if binocular else W
+    sh, sw = sub_bgr.shape[:2]
+    pw = max(8, int(eye_w * scale))
+    ph = max(8, int(pw * sh / sw))
+    if ph + 2 * margin_y > H or pw + 2 * margin_x > eye_w:
+        return out
+    small = cv2.resize(sub_bgr, (pw, ph), interpolation=cv2.INTER_AREA)
+    if border > 0:
+        small = cv2.copyMakeBorder(small[border:-border, border:-border], border, border, border, border,
+                                   cv2.BORDER_CONSTANT, value=(255, 255, 255))
+    y0 = H - ph - margin_y if "bottom" in position else margin_y
+    for e in range(2 if binocular else 1):
+        ex = e * eye_w
+        x0 = ex + eye_w - pw - margin_x if "right" in position else ex + margin_x
+        out[y0:y0 + ph, x0:x0 + pw] = small
+    return out
+
+# ========================================================
 # image server
 # ========================================================
 class ImageServer:
@@ -1461,10 +1488,33 @@ class ImageServer:
         try:
             interval = 1.0 / camera.get_fps()
             webrtc_codec = camera.get_webrtc_codec()
+            # optional PiP: cam_config[cam_topic]["pip"] = {enable, source, scale, margin_x, margin_y, position}
+            pip_cfg = (self._cam_config.get(cam_topic, {}) or {}).get("pip") or {}
+            pip_src = None
+            pip_binocular = bool(self._cam_config.get(cam_topic, {}).get("binocular", False))
+            if pip_cfg.get("enable", False):
+                pip_src = self._cameras.get(pip_cfg.get("source"))
+                if pip_src is None:
+                    logger_mp.warning(f"[Image Server] PiP source '{pip_cfg.get('source')}' not running, PiP disabled for {cam_topic}.")
+                else:
+                    logger_mp.info(f"[Image Server] PiP enabled: {pip_cfg.get('source')} -> {cam_topic} ({pip_cfg.get('position', 'bottom-right')})")
             next_frame_time = time.monotonic()
             while not self._stop_event.is_set():
                 bgr_frame = camera.get_bgr_frame()
 
+                if bgr_frame is not None and pip_src is not None:
+                    sub = pip_src.get_bgr_frame()
+                    if sub is None and pip_src.enable_zmq():
+                        jpg = pip_src.get_jpeg_bytes()
+                        if jpg is not None:
+                            sub = cv2.imdecode(np.frombuffer(jpg, np.uint8), cv2.IMREAD_COLOR)
+                    if sub is not None:
+                        bgr_frame = _overlay_pip(bgr_frame, sub, pip_binocular,
+                                                 scale=float(pip_cfg.get("scale", 0.3)),
+                                                 margin_x=int(pip_cfg.get("margin_x", 20)),
+                                                 margin_y=int(pip_cfg.get("margin_y", 20)),
+                                                 position=str(pip_cfg.get("position", "bottom-right")))
+
                 if bgr_frame is not None:
                     self._webrtc_publisher_manager.publish(bgr_frame, camera.get_webrtc_port(), codec_pref=webrtc_codec)
                 else:
PATCH
  echo "[ok] image_server.py にPiPを追加 (backup: $PY.bak_pip)"
fi

if grep -q "^  pip:" "$YAML"; then
  echo "[skip] yaml に pip 設定あり"
else
  cp "$YAML" "$YAML.bak_pip"
  # head_camera ブロック内の最初の physical_path 行の後ろに pip 設定を挿入
  sed -i '0,/^  physical_path:/{/^  physical_path:/a\
\
  # Picture-in-Picture: 別カメラを右下に小さく重ねる (WebRTC映像のみ)\
  pip:\
    enable: true\
    source: left_wrist_camera   # 重ねるカメラのtopic\
    position: bottom-right      # bottom-left / top-right / top-left\
    scale: 0.3                  # 片目幅に対する小窓幅\
    margin_x: 20\
    margin_y: 20
}' "$YAML"
  echo "[ok] yaml に pip 設定を追加 (backup: $YAML.bak_pip)"
fi

python3 -m py_compile "$PY" && echo "[ok] 構文チェック通過"
echo "--- head_camera.pip ---"
sed -n '/^  pip:/,/margin_y/p' "$YAML"
