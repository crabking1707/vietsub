import asyncio
import gc
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from pathlib import Path
from typing import List, Optional, Tuple

import customtkinter as ctk
import edge_tts
import psutil
import requests
from tkinter import filedialog, messagebox


APP_VERSION = "3.0.39"
APP_TITLE = f"Cua Vietsub Desktop v{APP_VERSION} — Laptop Windows (x64)"


def get_app_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


def find_binary(name: str) -> str:
    app_dir = get_app_dir()
    candidates = [
        app_dir / name,
        app_dir / "bin" / name,
        Path(shutil.which(name) or ""),
    ]
    for p in candidates:
        if p and str(p) and p.is_file():
            return str(p)
    return name


def detect_best_hw_encoder(ffmpeg_bin: str) -> Tuple[str, str]:
    """Auto-detect NVIDIA NVENC (Acer Nitro RTX) -> Intel QSV (i7-13620H) -> CPU libx264."""
    try:
        out = subprocess.check_output(
            [ffmpeg_bin, "-hide_banner", "-encoders"],
            stderr=subprocess.STDOUT,
            text=True,
            timeout=6,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
    except Exception:
        return ("libx264", "CPU libx264 (Đa luồng)")

    test_candidates = [
        ("h264_nvenc", "NVIDIA NVENC GPU (Siêu tốc)"),
        ("h264_qsv", "Intel QuickSync GPU (Nhanh)"),
    ]
    for enc, label in test_candidates:
        if enc in out:
            try:
                cmd = [
                    ffmpeg_bin,
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    "color=c=black:s=256x144:d=0.1",
                    "-c:v",
                    enc,
                    "-f",
                    "null",
                    "-",
                ]
                res = subprocess.run(
                    cmd,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=6,
                    creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
                )
                if res.returncode == 0:
                    return (enc, label)
            except Exception:
                continue
    return ("libx264", "CPU libx264 (Đa luồng)")


@dataclass
class SrtSegment:
    index: int
    start: float
    end: float
    text: str


def parse_srt_time(ts: str) -> float:
    ts = ts.strip().replace(",", ".")
    parts = ts.split(":")
    if len(parts) != 3:
        return 0.0
    h, m, s = parts
    return int(h) * 3600.0 + int(m) * 60.0 + float(s)


def format_ass_time(sec: float) -> str:
    sec = max(0.0, sec)
    h = int(sec // 3600)
    m = int((sec % 3600) // 60)
    s = sec % 60
    return f"{h}:{m:02d}:{s:05.2f}"


def parse_srt_file(path: Path) -> List[SrtSegment]:
    raw = path.read_text(encoding="utf-8-sig", errors="replace")
    blocks = re.split(r"\r?\n\s*\r?\n", raw.strip())
    segments: List[SrtSegment] = []
    for i, block in enumerate(blocks, 1):
        lines = [ln.strip() for ln in block.splitlines() if ln.strip()]
        if len(lines) < 2:
            continue
        time_line_idx = 0
        for idx, ln in enumerate(lines):
            if "-->" in ln:
                time_line_idx = idx
                break
        if "-->" not in lines[time_line_idx]:
            continue
        t_parts = lines[time_line_idx].split("-->")
        start = parse_srt_time(t_parts[0])
        end = parse_srt_time(t_parts[1].split()[0])
        text = " ".join(lines[time_line_idx + 1 :]).strip()
        text = re.sub(r"<[^>]+>", "", text).strip()
        if text and end > start:
            segments.append(SrtSegment(index=len(segments) + 1, start=start, end=end, text=text))
    return segments


def contains_chinese(text: str) -> bool:
    return bool(re.search(r"[\u4e00-\u9fff]", text))


def translate_segments_gemini(
    segments: List[SrtSegment],
    api_key: str,
    on_status,
    cancel_event: threading.Event,
) -> List[SrtSegment]:
    if not api_key.strip():
        return segments
    url = (
        "https://generativelanguage.googleapis.com/v1beta/models/"
        f"gemini-2.5-flash:generateContent?key={api_key.strip()}"
    )
    batch_size = 35
    out: List[SrtSegment] = list(segments)
    total = len(segments)
    for start_i in range(0, total, batch_size):
        if cancel_event.is_set():
            break
        batch = segments[start_i : start_i + batch_size]
        on_status(f"Đang dịch Gemini AI ({min(start_i + batch_size, total)}/{total} câu)...")
        numbered = "\n".join(f"{seg.index}|||{seg.text}" for seg in batch)
        prompt = (
            "Dịch các dòng phụ đề hoạt hình 2D/3D Trung Quốc sau sang tiếng Việt tự nhiên, "
            "ngắn gọn, cuốn hút như giọng review phim. Giữ nguyên định dạng `SỐ|||Nội dung tiếng Việt`, "
            "không giải thích thêm:\n\n" + numbered
        )
        payload = {
            "contents": [{"parts": [{"text": prompt}]}],
            "generationConfig": {"temperature": 0.25},
        }
        try:
            resp = requests.post(url, json=payload, timeout=45)
            data = resp.json()
            text_out = (
                data.get("candidates", [{}])[0]
                .get("content", {})
                .get("parts", [{}])[0]
                .get("text", "")
            )
            mapped = {}
            for line in text_out.splitlines():
                if "|||" in line:
                    k, v = line.split("|||", 1)
                    k_digits = re.sub(r"\D", "", k)
                    if k_digits:
                        mapped[int(k_digits)] = v.strip()
            for offset, seg in enumerate(batch):
                if seg.index in mapped and mapped[seg.index]:
                    out[start_i + offset] = SrtSegment(
                        index=seg.index,
                        start=seg.start,
                        end=seg.end,
                        text=mapped[seg.index],
                    )
        except Exception:
            pass
    return out


def probe_duration(ffprobe_bin: str, media_path: Path) -> float:
    try:
        out = subprocess.check_output(
            [
                ffprobe_bin,
                "-v",
                "error",
                "-show_entries",
                "format=duration",
                "-of",
                "default=noprint_wrappers=1:nokey=1",
                str(media_path),
            ],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=15,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
        return max(0.1, float(out.strip()))
    except Exception:
        return 0.0


def build_ass_subtitle(
    segments: List[SrtSegment],
    ass_path: Path,
    video_w: int,
    video_h: int,
    blur_top_ratio: float,
    blur_height_ratio: float,
    watermark_text: str,
) -> None:
    font_size = max(28, int(video_h * 0.048))
    margin_v = max(18, int(video_h * max(0.02, 1.0 - blur_top_ratio - blur_height_ratio * 0.88)))
    wm_size = max(22, int(video_h * 0.032))

    header = f"""[Script Info]
ScriptType: v4.00+
PlayResX: {video_w}
PlayResY: {video_h}
WrapStyle: 1
ScaledBorderAndShadow: yes

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,{font_size},&H00000000,&H000000FF,&H00FFFFFF,&H80000000,-1,0,0,0,100,100,0,0,1,3.2,1.2,2,50,50,{margin_v},1
Style: Watermark,Arial,{wm_size},&H00FFFFFF,&H000000FF,&H00000000,&H64000000,-1,0,0,0,100,100,0,0,1,2.0,1.0,7,28,28,22,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""
    lines = [header]
    if watermark_text.strip():
        safe_wm = watermark_text.strip().replace("{", "").replace("}", "")
        lines.append(f"Dialogue: 2,0:00:00.00,9:59:59.00,Watermark,,0,0,0,,{safe_wm}\n")

    for seg in segments:
        txt = seg.text.replace("\n", "\\N").replace("{", "").replace("}", "").strip()
        if not txt:
            continue
        lines.append(
            f"Dialogue: 1,{format_ass_time(seg.start)},{format_ass_time(seg.end)},Default,,0,0,0,,{txt}\n"
        )
    ass_path.write_text("".join(lines), encoding="utf-8")


async def _synth_edge_tts_one(text: str, voice: str, rate_str: str, out_mp3: Path) -> bool:
    for _ in range(3):
        try:
            comm = edge_tts.Communicate(text=text, voice=voice, rate=rate_str)
            await comm.save(str(out_mp3))
            if out_mp3.is_file() and out_mp3.stat().st_size > 256:
                return True
        except Exception:
            await asyncio.sleep(0.4)
    return False


def synthesize_tts_sync(text: str, voice: str, rate_pct: int, out_mp3: Path) -> bool:
    rate_str = f"+{rate_pct}%" if rate_pct >= 0 else f"{rate_pct}%"
    return asyncio.run(_synth_edge_tts_one(text, voice, rate_str, out_mp3))


def escape_ffmpeg_path(p: Path) -> str:
    s = str(p.resolve()).replace("\\", "/")
    s = s.replace(":", "\\:")
    s = s.replace("'", "\\'")
    return s


class CuaVietsubDesktopApp(ctk.CTk):
    def __init__(self):
        super().__init__()
        ctk.set_appearance_mode("dark")
        ctk.set_default_color_theme("blue")

        self.title(APP_TITLE)
        self.geometry("1040x760")
        self.minsize(920, 680)

        self.app_dir = get_app_dir()
        self.settings_path = self.app_dir / "cuavietsub_desktop_settings.json"
        self.output_dir = Path.home() / "Videos" / "CuaVietsub_Output"
        self.output_dir.mkdir(parents=True, exist_ok=True)

        self.ffmpeg_bin = find_binary("ffmpeg.exe" if os.name == "nt" else "ffmpeg")
        self.ffprobe_bin = find_binary("ffprobe.exe" if os.name == "nt" else "ffprobe")
        self.hw_encoder, self.hw_encoder_label = detect_best_hw_encoder(self.ffmpeg_bin)

        vm = psutil.virtual_memory()
        self.total_ram_gb = round(vm.total / (1024**3), 1)
        self.max_ram_limit_gb = max(3.0, round(self.total_ram_gb - 2.0, 1))
        self.cpu_threads = os.cpu_count() or 8

        self.saved = self._load_settings()
        default_ram = min(self.max_ram_limit_gb, max(2.0, float(self.saved.get("ram_limit_gb", min(8.0, self.max_ram_limit_gb)))))

        # State vars
        self.video_path_var = ctk.StringVar(value="")
        self.srt_path_var = ctk.StringVar(value="")
        self.ram_limit_var = ctk.DoubleVar(value=default_ram)
        self.video_speed_var = ctk.StringVar(value=str(self.saved.get("video_speed", "0.8")))
        self.resolution_var = ctk.StringVar(value=str(self.saved.get("resolution", "1280x720 (720p)")))
        self.voice_var = ctk.StringVar(value=str(self.saved.get("voice", "vi-VN-NamMinhNeural")))
        self.tts_rate_var = ctk.IntVar(value=int(self.saved.get("tts_rate", 12)))
        self.bgm_vol_var = ctk.DoubleVar(value=float(self.saved.get("bgm_vol", 0.15)))
        self.blur_top_var = ctk.DoubleVar(value=float(self.saved.get("blur_top", 0.79)))
        self.blur_height_var = ctk.DoubleVar(value=float(self.saved.get("blur_height", 0.145)))
        self.watermark_var = ctk.StringVar(value=str(self.saved.get("watermark", "crabking vietsub")))
        self.gemini_key_var = ctk.StringVar(value=str(self.saved.get("gemini_key", "")))
        self.export_highlight_var = ctk.BooleanVar(value=bool(self.saved.get("export_highlight", True)))
        self.status_var = ctk.StringVar(value="Sẵn sàng • Chọn video + file SRT để bắt đầu xuất siêu tốc trên laptop.")

        self.is_running = False
        self.cancel_event = threading.Event()
        self.active_proc: Optional[subprocess.Popen] = None
        self.process_handle = psutil.Process(os.getpid())

        self._build_ui()
        self._update_ram_policy_labels()
        self._schedule_resource_poll()

    def _load_settings(self) -> dict:
        try:
            if self.settings_path.is_file():
                return json.loads(self.settings_path.read_text(encoding="utf-8"))
        except Exception:
            pass
        return {}

    def _save_settings(self):
        data = {
            "ram_limit_gb": round(self.ram_limit_var.get(), 1),
            "video_speed": self.video_speed_var.get(),
            "resolution": self.resolution_var.get(),
            "voice": self.voice_var.get(),
            "tts_rate": int(self.tts_rate_var.get()),
            "bgm_vol": round(self.bgm_vol_var.get(), 2),
            "blur_top": round(self.blur_top_var.get(), 3),
            "blur_height": round(self.blur_height_var.get(), 3),
            "watermark": self.watermark_var.get(),
            "gemini_key": self.gemini_key_var.get(),
            "export_highlight": bool(self.export_highlight_var.get()),
        }
        try:
            self.settings_path.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        except Exception:
            pass

    def _compute_worker_budget(self) -> Tuple[int, int]:
        """Convert RAM slider (GB) -> (tts_workers, ffmpeg_threads) tuned for Acer Nitro i7-13620H 16GB."""
        ram_gb = self.ram_limit_var.get()
        if ram_gb <= 4.0:
            tts_w = 2
            ff_t = min(self.cpu_threads, 4)
        elif ram_gb <= 6.5:
            tts_w = 4
            ff_t = min(self.cpu_threads, 6)
        elif ram_gb <= 9.5:
            tts_w = 6
            ff_t = min(self.cpu_threads, 10)
        else:
            tts_w = 10
            ff_t = min(self.cpu_threads, max(12, self.cpu_threads - 2))
        return tts_w, ff_t

    def _build_ui(self):
        # Top Header Bar
        header = ctk.CTkFrame(self, fg_color="#111827", corner_radius=0, height=62)
        header.pack(fill="x", side="top")
        ctk.CTkLabel(
            header,
            text="🎬 Cua Vietsub Desktop",
            font=ctk.CTkFont(size=22, weight="bold"),
            text_color="#38BDF8",
        ).pack(side="left", padx=20, pady=14)
        ctk.CTkLabel(
            header,
            text=f"v{APP_VERSION} • {self.hw_encoder_label} • {self.cpu_threads} luồng CPU • {self.total_ram_gb:.0f} GB RAM",
            font=ctk.CTkFont(size=12),
            text_color="#9CA3AF",
        ).pack(side="left", padx=8)
        ctk.CTkButton(
            header,
            text="📂 Mở thư mục xuất",
            width=145,
            height=32,
            fg_color="#1F2937",
            hover_color="#374151",
            command=self._open_output_dir,
        ).pack(side="right", padx=16)

        # RAM Control & Live Monitor Banner (Always visible!)
        ram_card = ctk.CTkFrame(self, fg_color="#0F172A", border_width=1, border_color="#1E3A5F", corner_radius=12)
        ram_card.pack(fill="x", padx=18, pady=(12, 6))

        top_ram_row = ctk.CTkFrame(ram_card, fg_color="transparent")
        top_ram_row.pack(fill="x", padx=14, pady=(10, 4))

        ctk.CTkLabel(
            top_ram_row,
            text="⚡ Giới hạn RAM cho CuaVietsub:",
            font=ctk.CTkFont(size=13, weight="bold"),
            text_color="#E2E8F0",
        ).pack(side="left")

        self.ram_limit_badge = ctk.CTkLabel(
            top_ram_row,
            text="",
            font=ctk.CTkFont(size=13, weight="bold"),
            text_color="#38BDF8",
        )
        self.ram_limit_badge.pack(side="left", padx=8)

        self.live_sys_label = ctk.CTkLabel(
            top_ram_row,
            text="RAM máy: -- / -- GB | CPU: --%",
            font=ctk.CTkFont(size=12),
            text_color="#94A3B8",
        )
        self.live_sys_label.pack(side="right")

        slider_row = ctk.CTkFrame(ram_card, fg_color="transparent")
        slider_row.pack(fill="x", padx=14, pady=(2, 6))

        ctk.CTkLabel(slider_row, text="2 GB (Nhẹ)", font=ctk.CTkFont(size=11), text_color="#94A3B8").pack(side="left")
        self.ram_slider = ctk.CTkSlider(
            slider_row,
            from_=2.0,
            to=self.max_ram_limit_gb,
            number_of_steps=int((self.max_ram_limit_gb - 2.0) * 2),
            variable=self.ram_limit_var,
            button_color="#38BDF8",
            progress_color="#0284C7",
            command=lambda _v: self._on_ram_slider_change(),
        )
        self.ram_slider.pack(side="left", fill="x", expand=True, padx=12)
        ctk.CTkLabel(
            slider_row,
            text=f"{self.max_ram_limit_gb:.0f} GB (Tối đa)",
            font=ctk.CTkFont(size=11),
            text_color="#94A3B8",
        ).pack(side="right")

        bar_row = ctk.CTkFrame(ram_card, fg_color="transparent")
        bar_row.pack(fill="x", padx=14, pady=(0, 10))
        self.ram_meter = ctk.CTkProgressBar(bar_row, height=8, progress_color="#22C55E")
        self.ram_meter.pack(side="left", fill="x", expand=True, padx=(0, 12))
        self.ram_meter.set(0.0)
        self.worker_budget_label = ctk.CTkLabel(
            bar_row,
            text="",
            font=ctk.CTkFont(size=11),
            text_color="#CBD5E1",
        )
        self.worker_budget_label.pack(side="right")

        # Main Tabs
        self.tabs = ctk.CTkTabview(self, corner_radius=12)
        self.tabs.pack(fill="both", expand=True, padx=18, pady=(4, 14))
        self.tab_studio = self.tabs.add("Studio Xuất Video")
        self.tab_settings = self.tabs.add("Cài Đặt & AI")

        self._build_studio_tab()
        self._build_settings_tab()

    def _build_studio_tab(self):
        # File Pickers
        files_frame = ctk.CTkFrame(self.tab_studio, fg_color="#111827", corner_radius=10)
        files_frame.pack(fill="x", padx=8, pady=8)

        # Video Row
        v_row = ctk.CTkFrame(files_frame, fg_color="transparent")
        v_row.pack(fill="x", padx=12, pady=(10, 6))
        ctk.CTkLabel(v_row, text="Video gốc:", width=95, anchor="w", font=ctk.CTkFont(weight="bold")).pack(side="left")
        ctk.CTkEntry(v_row, textvariable=self.video_path_var, placeholder_text="Chọn file video (.mp4, .mov, .mkv)...").pack(
            side="left", fill="x", expand=True, padx=8
        )
        ctk.CTkButton(v_row, text="Chọn Video", width=110, command=self._pick_video).pack(side="right")

        # SRT Row
        s_row = ctk.CTkFrame(files_frame, fg_color="transparent")
        s_row.pack(fill="x", padx=12, pady=(4, 10))
        ctk.CTkLabel(s_row, text="Phụ đề SRT:", width=95, anchor="w", font=ctk.CTkFont(weight="bold")).pack(side="left")
        ctk.CTkEntry(s_row, textvariable=self.srt_path_var, placeholder_text="Chọn file .srt (Việt hoặc Trung)...").pack(
            side="left", fill="x", expand=True, padx=8
        )
        ctk.CTkButton(s_row, text="Chọn SRT", width=110, fg_color="#7C3AED", hover_color="#6D28D9", command=self._pick_srt).pack(
            side="right"
        )

        # Quick Options Grid
        opts = ctk.CTkFrame(self.tab_studio, fg_color="#111827", corner_radius=10)
        opts.pack(fill="x", padx=8, pady=6)

        row1 = ctk.CTkFrame(opts, fg_color="transparent")
        row1.pack(fill="x", padx=12, pady=(10, 6))
        ctk.CTkLabel(row1, text="Tốc độ video:", width=100, anchor="w").pack(side="left")
        ctk.CTkSegmentedButton(
            row1,
            values=["0.6", "0.8", "0.9", "1.0"],
            variable=self.video_speed_var,
            command=lambda _v: self._save_settings(),
        ).pack(side="left", padx=(0, 20))

        ctk.CTkLabel(row1, text="Chuẩn 16:9:", width=85, anchor="w").pack(side="left")
        ctk.CTkOptionMenu(
            row1,
            values=["1280x720 (720p)", "1920x1080 (Full HD)"],
            variable=self.resolution_var,
            width=185,
            command=lambda _v: self._save_settings(),
        ).pack(side="left")

        row2 = ctk.CTkFrame(opts, fg_color="transparent")
        row2.pack(fill="x", padx=12, pady=(4, 10))
        ctk.CTkLabel(row2, text="Giọng đọc AI:", width=100, anchor="w").pack(side="left")
        ctk.CTkOptionMenu(
            row2,
            values=["vi-VN-NamMinhNeural", "vi-VN-HoaiMyNeural"],
            variable=self.voice_var,
            width=210,
            command=lambda _v: self._save_settings(),
        ).pack(side="left", padx=(0, 20))

        ctk.CTkCheckBox(
            row2,
            text="Tự xuất thêm bản Highlight + Outro 5s (TikTok / Facebook 30fps)",
            variable=self.export_highlight_var,
            command=self._save_settings,
        ).pack(side="left")

        # Action Buttons + Progress
        act_frame = ctk.CTkFrame(self.tab_studio, fg_color="#111827", corner_radius=10)
        act_frame.pack(fill="x", padx=8, pady=6)

        btn_row = ctk.CTkFrame(act_frame, fg_color="transparent")
        btn_row.pack(fill="x", padx=12, pady=(12, 8))

        self.start_btn = ctk.CTkButton(
            btn_row,
            text="🚀 BẮT ĐẦU XUẤT VIDEO (16:9 • 30FPS)",
            height=42,
            font=ctk.CTkFont(size=14, weight="bold"),
            fg_color="#0284C7",
            hover_color="#0369A1",
            command=self._start_processing,
        )
        self.start_btn.pack(side="left", fill="x", expand=True, padx=(0, 10))

        self.stop_btn = ctk.CTkButton(
            btn_row,
            text="⏹ Dừng",
            width=100,
            height=42,
            fg_color="#991B1B",
            hover_color="#7F1D1D",
            state="disabled",
            command=self._stop_processing,
        )
        self.stop_btn.pack(side="right")

        self.progress_bar = ctk.CTkProgressBar(act_frame, height=12, progress_color="#38BDF8")
        self.progress_bar.pack(fill="x", padx=12, pady=(2, 6))
        self.progress_bar.set(0.0)

        ctk.CTkLabel(
            act_frame,
            textvariable=self.status_var,
            anchor="w",
            font=ctk.CTkFont(size=12),
            text_color="#E2E8F0",
        ).pack(fill="x", padx=12, pady=(0, 10))

        # Log Box
        self.log_box = ctk.CTkTextbox(self.tab_studio, height=150, font=ctk.CTkFont(family="Consolas", size=11))
        self.log_box.pack(fill="both", expand=True, padx=8, pady=(4, 6))
        self._append_log(f"Cua Vietsub Desktop v{APP_VERSION} đã sẵn sàng trên {os.environ.get('COMPUTERNAME', 'Laptop')}.")
        self._append_log(f"Bộ mã hóa GPU/CPU tự động: {self.hw_encoder_label} ({self.hw_encoder}).")

    def _build_settings_tab(self):
        box = ctk.CTkFrame(self.tab_settings, fg_color="#111827", corner_radius=10)
        box.pack(fill="both", expand=True, padx=8, pady=8)

        def add_row(label: str, widget_fn):
            r = ctk.CTkFrame(box, fg_color="transparent")
            r.pack(fill="x", padx=16, pady=8)
            ctk.CTkLabel(r, text=label, width=210, anchor="w", font=ctk.CTkFont(weight="bold")).pack(side="left")
            widget_fn(r)

        add_row(
            "Watermark góc trên trái:",
            lambda r: ctk.CTkEntry(r, textvariable=self.watermark_var, width=280).pack(side="left"),
        )
        add_row(
            "Gemini API Key (nếu SRT Trung):",
            lambda r: ctk.CTkEntry(r, textvariable=self.gemini_key_var, show="*", width=360, placeholder_text="AIza... (bỏ trống nếu SRT đã là tiếng Việt)").pack(
                side="left"
            ),
        )
        add_row(
            "Tăng tốc giọng đọc (%):",
            lambda r: ctk.CTkSlider(r, from_=-10, to=35, number_of_steps=45, variable=self.tts_rate_var, width=260).pack(
                side="left"
            ),
        )
        add_row(
            "Âm lượng nhạc nền gốc (0-0.5):",
            lambda r: ctk.CTkSlider(r, from_=0.0, to=0.5, number_of_steps=25, variable=self.bgm_vol_var, width=260).pack(
                side="left"
            ),
        )
        add_row(
            "Vị trí dọc thanh che sub (0.6-0.9):",
            lambda r: ctk.CTkSlider(r, from_=0.60, to=0.90, number_of_steps=30, variable=self.blur_top_var, width=260).pack(
                side="left"
            ),
        )
        add_row(
            "Độ cao thanh che sub (0.08-0.25):",
            lambda r: ctk.CTkSlider(r, from_=0.08, to=0.25, number_of_steps=17, variable=self.blur_height_var, width=260).pack(
                side="left"
            ),
        )

        ctk.CTkButton(
            box,
            text="💾 Lưu cài đặt",
            width=160,
            height=36,
            command=self._save_and_notify,
        ).pack(anchor="w", padx=16, pady=16)

    def _save_and_notify(self):
        self._save_settings()
        self._append_log("Đã lưu cài đặt thành công.")
        messagebox.showinfo("Cua Vietsub", "Đã lưu cấu hình cài đặt!")

    def _on_ram_slider_change(self):
        self._update_ram_policy_labels()
        self._save_settings()

    def _update_ram_policy_labels(self):
        limit_gb = round(self.ram_limit_var.get(), 1)
        tts_w, ff_t = self._compute_worker_budget()
        self.ram_limit_badge.configure(text=f"{limit_gb:.1f} GB / {self.total_ram_gb:.0f} GB")
        self.worker_budget_label.configure(text=f"Cấu hình chạy: {tts_w} luồng TTS • {ff_t} luồng FFmpeg")

    def _schedule_resource_poll(self):
        try:
            vm = psutil.virtual_memory()
            used_gb = vm.used / (1024**3)
            app_mb = self.process_handle.memory_info().rss / (1024**2)
            cpu_pct = psutil.cpu_percent(interval=None)
            limit_gb = max(2.0, self.ram_limit_var.get())

            self.live_sys_label.configure(
                text=f"RAM máy: {used_gb:.1f}/{self.total_ram_gb:.0f} GB (App: {app_mb:.0f} MB) | CPU: {cpu_pct:.0f}%"
            )
            ratio = min(1.0, used_gb / max(1.0, self.total_ram_gb))
            self.ram_meter.set(ratio)
            if used_gb >= limit_gb:
                self.ram_meter.configure(progress_color="#EF4444")
            elif ratio >= 0.72:
                self.ram_meter.configure(progress_color="#F59E0B")
            else:
                self.ram_meter.configure(progress_color="#22C55E")
        except Exception:
            pass
        self.after(1000, self._schedule_resource_poll)

    def _append_log(self, msg: str):
        ts = time.strftime("%H:%M:%S")
        self.log_box.insert("end", f"[{ts}] {msg}\n")
        self.log_box.see("end")

    def _log_safe(self, msg: str):
        self.after(0, lambda: self._append_log(msg))

    def _status_safe(self, msg: str, prog: Optional[float] = None):
        def _upd():
            self.status_var.set(msg)
            if prog is not None:
                self.progress_bar.set(max(0.0, min(1.0, prog)))
        self.after(0, _upd)

    def _open_output_dir(self):
        self.output_dir.mkdir(parents=True, exist_ok=True)
        if os.name == "nt":
            os.startfile(str(self.output_dir))

    def _pick_video(self):
        p = filedialog.askopenfilename(
            title="Chọn video gốc",
            filetypes=[("Video files", "*.mp4 *.mov *.mkv *.avi *.webm"), ("All files", "*.*")],
        )
        if p:
            self.video_path_var.set(p)
            self._append_log(f"Đã chọn video: {Path(p).name}")

    def _pick_srt(self):
        p = filedialog.askopenfilename(
            title="Chọn file phụ đề SRT",
            filetypes=[("Subtitle SRT", "*.srt"), ("All files", "*.*")],
        )
        if p:
            self.srt_path_var.set(p)
            self._append_log(f"Đã chọn phụ đề: {Path(p).name}")

    def _stop_processing(self):
        self.cancel_event.set()
        if self.active_proc and self.active_proc.poll() is None:
            try:
                self.active_proc.terminate()
            except Exception:
                pass
        self._status_safe("Đang dừng tiến trình...")
        self._log_safe("Người dùng yêu cầu dừng xử lý.")

    def _start_processing(self):
        if self.is_running:
            return
        v_path = Path(self.video_path_var.get().strip())
        s_path = Path(self.srt_path_var.get().strip())
        if not v_path.is_file():
            messagebox.showwarning("Thiếu video", "Vui lòng chọn file video gốc trước.")
            return
        if not s_path.is_file():
            messagebox.showwarning("Thiếu phụ đề", "Vui lòng chọn file phụ đề .srt trước.")
            return

        self._save_settings()
        self.is_running = True
        self.cancel_event.clear()
        self.start_btn.configure(state="disabled")
        self.stop_btn.configure(state="normal")
        self.progress_bar.set(0.02)

        threading.Thread(
            target=self._run_pipeline_worker,
            args=(v_path, s_path),
            daemon=True,
        ).start()

    def _run_ffmpeg(self, args: List[str], total_sec: float, base_prog: float, weight: float, label: str):
        cmd = [self.ffmpeg_bin, "-y", "-hide_banner", "-loglevel", "error", "-progress", "pipe:1"] + args
        self._log_safe(f"Chạy FFmpeg ({label})...")
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
        self.active_proc = proc
        assert proc.stdout is not None
        for line in proc.stdout:
            if self.cancel_event.is_set():
                proc.terminate()
                raise RuntimeError("Đã hủy theo yêu cầu.")
            if line.startswith("out_time_us="):
                try:
                    us = int(line.split("=", 1)[1].strip())
                    sec = us / 1_000_000.0
                    frac = min(1.0, max(0.0, sec / max(1.0, total_sec)))
                    self._status_safe(f"{label} ({int(frac * 100)}%)", base_prog + frac * weight)
                except Exception:
                    pass
        _, err = proc.communicate()
        self.active_proc = None
        if proc.returncode != 0:
            raise RuntimeError(f"FFmpeg lỗi ({label}): {err.strip()[-260:]}")

    def _run_pipeline_worker(self, video_path: Path, srt_path: Path):
        tmp_dir = Path(tempfile.mkdtemp(prefix="cuavietsub_win_"))
        try:
            tts_workers, ff_threads = self._compute_worker_budget()
            ram_limit_gb = self.ram_limit_var.get()
            speed = float(self.video_speed_var.get())
            is_fhd = "1920x1080" in self.resolution_var.get()
            out_w, out_h = (1920, 1080) if is_fhd else (1280, 720)
            voice = self.voice_var.get()
            tts_rate = int(self.tts_rate_var.get())
            bgm_vol = float(self.bgm_vol_var.get())
            blur_top = float(self.blur_top_var.get())
            blur_h = float(self.blur_height_var.get())
            wm_text = self.watermark_var.get().strip()

            self._log_safe(
                f"Bắt đầu xử lý | RAM giới hạn: {ram_limit_gb:.1f} GB | {tts_workers} TTS workers | {ff_threads} luồng FFmpeg | {out_w}x{out_h} 30fps"
            )
            self._status_safe("Bước 1/4: Đọc phụ đề SRT...", 0.05)
            segments = parse_srt_file(srt_path)
            if not segments:
                raise RuntimeError("File SRT không có câu thoại hợp lệ.")

            # Auto-translate if Chinese SRT + Gemini key provided
            sample_txt = " ".join(s.text for s in segments[:10])
            if contains_chinese(sample_txt) and self.gemini_key_var.get().strip():
                segments = translate_segments_gemini(
                    segments,
                    self.gemini_key_var.get(),
                    lambda m: self._status_safe(m, 0.12),
                    self.cancel_event,
                )

            # Scale SRT timestamps if video speed < 1.0
            scale_factor = 1.0 / max(0.5, min(1.0, speed))
            scaled_segs = [
                SrtSegment(
                    index=s.index,
                    start=s.start * scale_factor,
                    end=s.end * scale_factor,
                    text=s.text,
                )
                for s in segments
            ]

            # Step 2: Parallel Edge-TTS with RAM-limit watchdog
            self._status_safe(f"Bước 2/4: Lồng tiếng AI {len(scaled_segs)} câu ({tts_workers} luồng)...", 0.18)
            tts_dir = tmp_dir / "tts"
            tts_dir.mkdir(exist_ok=True)
            wav_clips: List[Tuple[SrtSegment, Path]] = []

            def _gen_one(seg: SrtSegment) -> Optional[Tuple[SrtSegment, Path]]:
                if self.cancel_event.is_set():
                    return None
                # Respect RAM slider limit
                while psutil.virtual_memory().used / (1024**3) > ram_limit_gb and not self.cancel_event.is_set():
                    gc.collect()
                    time.sleep(0.35)
                mp3_p = tts_dir / f"seg_{seg.index:05d}.mp3"
                ok = synthesize_tts_sync(seg.text, voice, tts_rate, mp3_p)
                return (seg, mp3_p) if ok else None

            done_cnt = 0
            with ThreadPoolExecutor(max_workers=tts_workers) as pool:
                futs = [pool.submit(_gen_one, seg) for seg in scaled_segs]
                for fut in as_completed(futs):
                    if self.cancel_event.is_set():
                        raise RuntimeError("Đã hủy theo yêu cầu.")
                    res = fut.result()
                    if res:
                        wav_clips.append(res)
                    done_cnt += 1
                    self._status_safe(
                        f"Bước 2/4: Lồng tiếng AI ({done_cnt}/{len(scaled_segs)} câu)...",
                        0.18 + 0.30 * (done_cnt / max(1, len(scaled_segs))),
                    )

            wav_clips.sort(key=lambda x: x[0].index)
            self._log_safe(f"Đã tạo giọng đọc thành công: {len(wav_clips)}/{len(scaled_segs)} câu.")

            # Step 3: Build master dub WAV track aligned to timestamps
            self._status_safe("Bước 3/4: Ghép track âm thanh lồng tiếng chuẩn...", 0.50)
            src_dur = probe_duration(self.ffprobe_bin, video_path)
            target_dur = max(src_dur * scale_factor, (scaled_segs[-1].end + 1.0) if scaled_segs else 1.0)
            master_dub_wav = tmp_dir / "master_dub.wav"

            # Mix clips in batches of 40 so FFmpeg command line & RAM stay low!
            batch_wavs: List[Path] = []
            for b_idx in range(0, len(wav_clips), 40):
                if self.cancel_event.is_set():
                    raise RuntimeError("Đã hủy theo yêu cầu.")
                chunk = wav_clips[b_idx : b_idx + 40]
                b_out = tmp_dir / f"dub_batch_{b_idx}.wav"
                ff_args: List[str] = ["-f", "lavfi", "-t", f"{target_dur:.2f}", "-i", "anullsrc=r=44100:cl=stereo"]
                filter_parts: List[str] = []
                mix_labels = ["[0:a]"]
                for i, (seg, mp3_p) in enumerate(chunk, 1):
                    ff_args += ["-i", str(mp3_p)]
                    delay_ms = max(0, int(seg.start * 1000))
                    filter_parts.append(f"[{i}:a]aresample=44100,adelay={delay_ms}|{delay_ms}[a{i}]")
                    mix_labels.append(f"[a{i}]")
                filter_str = ";".join(filter_parts) + f";{''.join(mix_labels)}amix=inputs={len(mix_labels)}:duration=first:normalize=0[aout]"
                ff_args += ["-filter_complex", filter_str, "-map", "[aout]", "-ar", "44100", "-ac", "2", str(b_out)]
                self._run_ffmpeg(ff_args, target_dur, 0.50, 0.08 / max(1, math.ceil(len(wav_clips) / 40)), f"Trộn giọng đợt {b_idx // 40 + 1}")
                batch_wavs.append(b_out)

            if len(batch_wavs) == 1:
                shutil.copy2(batch_wavs[0], master_dub_wav)
            elif len(batch_wavs) > 1:
                ff_args = []
                for bw in batch_wavs:
                    ff_args += ["-i", str(bw)]
                labels = "".join(f"[{i}:a]" for i in range(len(batch_wavs)))
                ff_args += [
                    "-filter_complex",
                    f"{labels}amix=inputs={len(batch_wavs)}:duration=first:normalize=0[aout]",
                    "-map",
                    "[aout]",
                    "-ar",
                    "44100",
                    "-ac",
                    "2",
                    str(master_dub_wav),
                ]
                self._run_ffmpeg(ff_args, target_dur, 0.58, 0.04, "Gộp âm thanh tổng")
            else:
                self._run_ffmpeg(
                    ["-f", "lavfi", "-t", f"{target_dur:.2f}", "-i", "anullsrc=r=44100:cl=stereo", str(master_dub_wav)],
                    target_dur,
                    0.58,
                    0.02,
                    "Tạo track âm thanh trống",
                )

            # Step 4: Render final 16:9 30fps CFR video with blur bar + ASS subs + watermark + GPU encoder!
            ass_path = tmp_dir / "subs.ass"
            build_ass_subtitle(scaled_segs, ass_path, out_w, out_h, blur_top, blur_h, wm_text)

            bar_x = int(out_w * 0.05)
            bar_w = int(out_w * 0.90)
            bar_y = int(out_h * blur_top)
            bar_h_px = max(36, int(out_h * blur_h))

            v_filters = [
                f"setpts={scale_factor:.4f}*PTS",
                f"scale={out_w}:{out_h}:force_original_aspect_ratio=decrease",
                f"pad={out_w}:{out_h}:(ow-iw)/2:(oh-ih)/2:black",
                "fps=30",
                f"drawbox=x={bar_x}:y={bar_y}:w={bar_w}:h={bar_h_px}:color=black@0.78:t=fill",
                f"ass='{escape_ffmpeg_path(ass_path)}'",
            ]
            v_chain = ",".join(v_filters)

            # Audio filter: slow down original BGM + mix with master_dub_wav
            atempo = max(0.5, min(1.0, speed))
            a_filter = (
                f"[0:a]atempo={atempo:.3f},volume={bgm_vol:.2f}[bgm];"
                f"[1:a]volume=1.0[dub];"
                f"[bgm][dub]amix=inputs=2:duration=longest:normalize=0[aout]"
            )

            stamp = time.strftime("%Y%m%d_%H%M%S")
            out_main = self.output_dir / f"{video_path.stem}_Vietsub_16x9_{stamp}.mp4"

            enc_args = ["-c:v", self.hw_encoder]
            if self.hw_encoder == "h264_nvenc":
                enc_args += ["-preset", "p4", "-b:v", "3500k" if is_fhd else "2000k", "-maxrate", "4500k" if is_fhd else "2600k"]
            elif self.hw_encoder == "h264_qsv":
                enc_args += ["-preset", "fast", "-b:v", "3500k" if is_fhd else "2000k"]
            else:
                enc_args += ["-preset", "veryfast", "-crf", "22", "-threads", str(ff_threads)]

            render_args = [
                "-threads",
                str(ff_threads),
                "-i",
                str(video_path),
                "-i",
                str(master_dub_wav),
                "-filter_complex",
                f"[0:v]{v_chain}[vout];{a_filter}",
                "-map",
                "[vout]",
                "-map",
                "[aout]",
                *enc_args,
                "-r",
                "30",
                "-pix_fmt",
                "yuv420p",
                "-c:a",
                "aac",
                "-b:a",
                "128k",
                "-movflags",
                "+faststart",
                str(out_main),
            ]
            self._run_ffmpeg(render_args, target_dur, 0.62, 0.30, f"Bước 4/4: Xuất video 16:9 ({self.hw_encoder})")

            # Optional Highlight + Outro 5s (TikTok / Facebook 30fps CFR)
            if self.export_highlight_var.get() and out_main.is_file():
                hl_dur = target_dur if target_dur <= 600.0 else min(target_dur * 0.65, 540.0)
                out_hl = self.output_dir / f"{video_path.stem}_Highlight_Outro_{stamp}.mp4"
                outro_path = self.app_dir / "crabking_outro.mp4"
                if outro_path.is_file():
                    hl_args = [
                        "-threads",
                        str(ff_threads),
                        "-t",
                        f"{hl_dur:.2f}",
                        "-i",
                        str(out_main),
                        "-i",
                        str(outro_path),
                        "-filter_complex",
                        (
                            f"[0:v]scale={out_w}:{out_h}:force_original_aspect_ratio=decrease,pad={out_w}:{out_h}:(ow-iw)/2:(oh-ih)/2:black,fps=30,setsar=1[v0];"
                            f"[1:v]scale={out_w}:{out_h}:force_original_aspect_ratio=decrease,pad={out_w}:{out_h}:(ow-iw)/2:(oh-ih)/2:black,fps=30,setsar=1[v1];"
                            "[0:a]aresample=44100,aformat=channel_layouts=stereo[a0];"
                            "[1:a]aresample=44100,aformat=channel_layouts=stereo[a1];"
                            "[v0][a0][v1][a1]concat=n=2:v=1:a=1[vout][aout]"
                        ),
                        "-map",
                        "[vout]",
                        "-map",
                        "[aout]",
                        *enc_args,
                        "-r",
                        "30",
                        "-pix_fmt",
                        "yuv420p",
                        "-c:a",
                        "aac",
                        "-b:a",
                        "128k",
                        "-movflags",
                        "+faststart",
                        str(out_hl),
                    ]
                    self._run_ffmpeg(hl_args, hl_dur + 5.0, 0.92, 0.08, "Xuất bản Highlight + Outro 5s")
                    self._log_safe(f"Đã xuất bản Highlight + Outro: {out_hl.name}")

            self._status_safe(f"✅ Hoàn tất! Đã lưu tại: {out_main.name}", 1.0)
            self._log_safe(f"HOÀN TẤT! File chính: {out_main}")
            self.after(0, lambda: messagebox.showinfo("Hoàn tất", f"Đã xuất video xong!\n\n{out_main}"))
        except Exception as exc:
            self._status_safe(f"❌ Lỗi: {exc}")
            self._log_safe(f"LỖI: {exc}")
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)
            gc.collect()
            self.is_running = False
            self.after(0, lambda: self.start_btn.configure(state="normal"))
            self.after(0, lambda: self.stop_btn.configure(state="disabled"))


if __name__ == "__main__":
    app = CuaVietsubDesktopApp()
    app.mainloop()
