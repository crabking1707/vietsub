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
import urllib.parse
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import customtkinter as ctk
import edge_tts
import psutil
import requests
from PIL import Image, ImageDraw, ImageFilter, ImageFont
from tkinter import filedialog, messagebox


APP_VERSION = "3.0.41"
APP_TITLE = f"Cua Vietsub v{APP_VERSION}"

# iOS Dark Mode Palette (mirrors CuaVietsub iPhone UI in landscape!)
BG_OLED = "#000000"
CARD_BG = "#161618"
CARD_ELEVATED = "#1C1C1E"
CARD_BORDER = "#2C2C2E"
INPUT_BG = "#242426"
TEXT_PRIMARY = "#FFFFFF"
TEXT_SECONDARY = "#8E8E93"
ACCENT_CYAN = "#38BDF8"
ACCENT_BLUE = "#0A84FF"
ACCENT_PINK = "#FF2D55"
ACCENT_GREEN = "#30D158"
ACCENT_PURPLE = "#AF52DE"
ACCENT_YELLOW = "#FFD60A"
ACCENT_RED = "#FF453A"


def get_app_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


def find_binary(name: str) -> str:
    app_dir = get_app_dir()
    for p in [app_dir / name, app_dir / "bin" / name, Path(shutil.which(name) or "")]:
        if p and str(p) and p.is_file():
            return str(p)
    return name


def detect_best_hw_encoder(ffmpeg_bin: str) -> Tuple[str, str]:
    try:
        out = subprocess.check_output(
            [ffmpeg_bin, "-hide_banner", "-encoders"],
            stderr=subprocess.STDOUT,
            text=True,
            timeout=6,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
    except Exception:
        return ("libx264", "CPU libx264")

    for enc, label in [
        ("h264_nvenc", "NVIDIA NVENC GPU"),
        ("h264_qsv", "Intel QuickSync GPU"),
    ]:
        if enc in out:
            try:
                res = subprocess.run(
                    [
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
                    ],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=6,
                    creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
                )
                if res.returncode == 0:
                    return (enc, label)
            except Exception:
                continue
    return ("libx264", "CPU libx264")


@dataclass
class SrtSegment:
    index: int
    start: float
    end: float
    text: str


@dataclass
class QueueClip:
    title: str
    url: Path
    episode: str = ""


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


def format_clock(sec: float) -> str:
    sec = max(0, int(sec))
    m, s = divmod(sec, 60)
    h, m = divmod(m, 60)
    return f"{h}g {m}p {s}s" if h > 0 else f"{m}p {s}s"


def format_size_mb(size_bytes: int) -> str:
    mb = size_bytes / (1024 * 1024)
    if mb >= 1024:
        return f"{mb / 1024:.2f} GB"
    return f"{mb:.1f} MB"


def parse_srt_file(path: Path) -> List[SrtSegment]:
    raw = path.read_text(encoding="utf-8-sig", errors="replace")
    blocks = re.split(r"\r?\n\s*\r?\n", raw.strip())
    segments: List[SrtSegment] = []
    for block in blocks:
        lines = [ln.strip() for ln in block.splitlines() if ln.strip()]
        if len(lines) < 2:
            continue
        time_idx = next((i for i, ln in enumerate(lines) if "-->" in ln), -1)
        if time_idx < 0:
            continue
        t_parts = lines[time_idx].split("-->")
        start = parse_srt_time(t_parts[0])
        end = parse_srt_time(t_parts[1].split()[0])
        text = re.sub(r"<[^>]+>", "", " ".join(lines[time_idx + 1 :])).strip()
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
    out = list(segments)
    total = len(segments)
    for start_i in range(0, total, 35):
        if cancel_event.is_set():
            break
        batch = segments[start_i : start_i + 35]
        on_status(f"Đang dịch Gemini AI ({min(start_i + 35, total)}/{total} câu)...")
        numbered = "\n".join(f"{seg.index}|||{seg.text}" for seg in batch)
        prompt = (
            "Dịch các dòng phụ đề hoạt hình 2D/3D Trung Quốc sau sang tiếng Việt tự nhiên, "
            "ngắn gọn, cuốn hút như giọng review phim. Giữ nguyên định dạng `SỐ|||Nội dung tiếng Việt`, "
            "không giải thích thêm:\n\n" + numbered
        )
        try:
            resp = requests.post(
                url,
                json={"contents": [{"parts": [{"text": prompt}]}], "generationConfig": {"temperature": 0.25}},
                timeout=45,
            )
            text_out = (
                resp.json().get("candidates", [{}])[0].get("content", {}).get("parts", [{}])[0].get("text", "")
            )
            mapped = {}
            for line in text_out.splitlines():
                if "|||" in line:
                    k, v = line.split("|||", 1)
                    kd = re.sub(r"\D", "", k)
                    if kd:
                        mapped[int(kd)] = v.strip()
            for off, seg in enumerate(batch):
                if seg.index in mapped and mapped[seg.index]:
                    out[start_i + off] = SrtSegment(seg.index, seg.start, seg.end, mapped[seg.index])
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
    show_watermark: bool,
) -> None:
    font_size = max(28, int(video_h * 0.048))
    margin_v = max(18, int(video_h * max(0.02, 1.0 - blur_top_ratio - blur_height_ratio * 0.88)))
    wm_size = max(22, int(video_h * 0.036))

    header = f"""[Script Info]
ScriptType: v4.00+
PlayResX: {video_w}
PlayResY: {video_h}
WrapStyle: 1
ScaledBorderAndShadow: yes

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,{font_size},&H00000000,&H000000FF,&H00FFFFFF,&H80000000,-1,0,0,0,100,100,0,0,1,3.4,1.2,2,50,50,{margin_v},1
Style: Watermark,Arial,{wm_size},&H00000000,&H000000FF,&H00FFFFFF,&H80000000,-1,0,0,0,100,100,0,0,1,3.4,1.2,7,28,28,22,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""
    lines = [header]
    if show_watermark and watermark_text.strip():
        safe_wm = watermark_text.strip().replace("{", "").replace("}", "")
        lines.append(f"Dialogue: 2,0:00:00.00,9:59:59.00,Watermark,,0,0,0,,{safe_wm}\n")

    for seg in segments:
        txt = seg.text.replace("\n", "\\N").replace("{", "").replace("}", "").strip()
        if txt:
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
            await asyncio.sleep(0.35)
    return False


def synthesize_tts_sync(text: str, voice: str, rate_pct: int, out_mp3: Path) -> bool:
    rate_str = f"+{rate_pct}%" if rate_pct >= 0 else f"{rate_pct}%"
    return asyncio.run(_synth_edge_tts_one(text, voice, rate_str, out_mp3))


def escape_ffmpeg_path(p: Path) -> str:
    return str(p.resolve()).replace("\\", "/").replace(":", "\\:").replace("'", "\\'")


def fetch_bilibili_search(keyword: str) -> List[Dict[str, str]]:
    ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    headers = {"User-Agent": ua, "Referer": "https://www.bilibili.com/"}
    url = f"https://api.bilibili.com/x/web-interface/search/type?search_type=video&keyword={urllib.parse.quote(keyword)}&page=1"
    r = requests.get(url, headers=headers, timeout=15)
    data = r.json().get("data", {}).get("result", []) or []
    results = []
    for item in data[:20]:
        bvid = item.get("bvid", "")
        title = re.sub(r"<[^>]+>", "", item.get("title", "")).strip()
        dur = str(item.get("duration", ""))
        author = str(item.get("author", ""))
        if bvid and title:
            results.append({"bvid": bvid, "title": title, "duration": dur, "author": author})
    return results


def resolve_bilibili_mp4(bvid_or_url: str) -> Tuple[List[str], str]:
    m = re.search(r"(BV[0-9A-Za-z]{10})", bvid_or_url)
    if not m:
        raise RuntimeError("Không tìm thấy mã BV hợp lệ của Bilibili.")
    bvid = m.group(1)
    ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    headers = {"User-Agent": ua, "Referer": f"https://www.bilibili.com/video/{bvid}/", "Origin": "https://www.bilibili.com"}
    v = requests.get(f"https://api.bilibili.com/x/web-interface/view?bvid={bvid}", headers=headers, timeout=15).json()
    d = v.get("data") or {}
    cid = d.get("cid")
    title = (d.get("title") or f"Bilibili_{bvid}").strip()
    if not cid:
        raise RuntimeError("Không lấy được thông tin video Bilibili.")
    for ep in [
        f"https://api.bilibili.com/x/player/playurl?bvid={bvid}&cid={cid}&qn=64&fnval=1&platform=html5&high_quality=1",
        f"https://api.bilibili.com/x/player/playurl?bvid={bvid}&cid={cid}&qn=32&fnval=1&platform=html5",
    ]:
        p = requests.get(ep, headers=headers, timeout=15).json()
        durl = (p.get("data") or {}).get("durl") or []
        if durl:
            urls = []
            if durl[0].get("url"):
                urls.append(durl[0]["url"])
            for b in durl[0].get("backup_url") or []:
                if b and b not in urls:
                    urls.append(b)
            if urls:
                return urls, title
    raise RuntimeError("Không lấy được link MP4 từ Bilibili.")


class CuaVietsubDesktopApp(ctk.CTk):
    def __init__(self):
        super().__init__()
        ctk.set_appearance_mode("dark")
        ctk.set_default_color_theme("blue")

        self.title(APP_TITLE)
        self.geometry("1260x760")
        self.minsize(1100, 680)
        self.configure(fg_color=BG_OLED)

        self.app_dir = get_app_dir()
        self.settings_path = self.app_dir / "cuavietsub_desktop_settings.json"
        self.base_out_dir = Path.home() / "Videos" / "CuaVietsub"
        self.dir_exports = self.base_out_dir / "Video_Da_Xuat"
        self.dir_tiktok = self.base_out_dir / "TikTok"
        self.dir_facebook = self.base_out_dir / "Facebook"
        self.dir_downloads = self.base_out_dir / "Da_Tai"
        for d in [self.dir_exports, self.dir_tiktok, self.dir_facebook, self.dir_downloads]:
            d.mkdir(parents=True, exist_ok=True)

        self.ffmpeg_bin = find_binary("ffmpeg.exe" if os.name == "nt" else "ffmpeg")
        self.ffprobe_bin = find_binary("ffprobe.exe" if os.name == "nt" else "ffprobe")
        self.hw_encoder, self.hw_encoder_label = detect_best_hw_encoder(self.ffmpeg_bin)

        vm = psutil.virtual_memory()
        self.total_ram_gb = round(vm.total / (1024**3), 1)
        self.max_ram_limit_gb = max(3.0, round(self.total_ram_gb - 2.0, 1))
        self.cpu_threads = os.cpu_count() or 8
        self.process_handle = psutil.Process(os.getpid())

        self.saved = self._load_settings()
        default_ram = min(self.max_ram_limit_gb, max(2.0, float(self.saved.get("ram_limit_gb", min(8.0, self.max_ram_limit_gb)))))

        # Shared State (mirrors iOS AppSettings!)
        self.current_tab = "studio"
        self.video_path_var = ctk.StringVar(value="")
        self.srt_path_var = ctk.StringVar(value="")
        self.bgm_path_var = ctk.StringVar(value="")
        self.bgm_enabled_var = ctk.BooleanVar(value=False)

        self.ram_limit_var = ctk.DoubleVar(value=default_ram)
        self.slow_down_var = ctk.BooleanVar(value=bool(self.saved.get("slow_down", True)))
        self.video_speed_var = ctk.StringVar(value=str(self.saved.get("video_speed", "0.8")))
        self.resolution_var = ctk.StringVar(value=str(self.saved.get("resolution", "1280x720 (720p)")))
        self.voice_var = ctk.StringVar(value=str(self.saved.get("voice", "vi-VN-NamMinhNeural")))
        self.tts_rate_var = ctk.IntVar(value=int(self.saved.get("tts_rate", 12)))
        self.bgm_vol_var = ctk.DoubleVar(value=float(self.saved.get("bgm_vol", 0.15)))

        self.blur_top_var = ctk.DoubleVar(value=float(self.saved.get("blur_top", 0.79)))
        self.blur_height_var = ctk.DoubleVar(value=float(self.saved.get("blur_height", 0.145)))
        self.show_watermark_var = ctk.BooleanVar(value=bool(self.saved.get("show_watermark", True)))
        self.watermark_var = ctk.StringVar(value=str(self.saved.get("watermark", "crabking vietsub")))

        self.episode_var = ctk.StringVar(value=str(self.saved.get("episode", "1-4")))
        self.series_title_var = ctk.StringVar(value=str(self.saved.get("series_title", "")))
        self.thumb_style_var = ctk.StringVar(value=str(self.saved.get("thumb_style", "Tu Tiên Đỏ")))
        self.yt_handle_var = ctk.StringVar(value=str(self.saved.get("yt_handle", "@crabking-001")))
        self.gemini_key_var = ctk.StringVar(value=str(self.saved.get("gemini_key", "")))

        self.auto_tiktok_var = ctk.BooleanVar(value=bool(self.saved.get("auto_tiktok", True)))
        self.auto_facebook_var = ctk.BooleanVar(value=bool(self.saved.get("auto_facebook", True)))

        # Runtime state
        self.is_running = False
        self.cancel_event = threading.Event()
        self.active_proc: Optional[subprocess.Popen] = None
        self.last_output_video: Optional[Path] = None
        self.last_tiktok_video: Optional[Path] = None
        self.last_facebook_video: Optional[Path] = None
        self.last_shared_desc: str = ""
        self.preview_base_img: Optional[Image.Image] = None
        self.preview_ctk_img: Optional[ctk.CTkImage] = None
        self.srt_summary_var = ctk.StringVar(value="Chưa chọn file SRT")
        self.video_meta_var = ctk.StringVar(value="Chưa chọn video")
        self.status_badge_var = ctk.StringVar(value="Sẵn sàng")
        self.progress_detail_var = ctk.StringVar(value="Chọn video + file SRT để bắt đầu")
        self.progress_pct_var = ctk.StringVar(value="0%")
        self.queue_clips: List[QueueClip] = []
        self.bili_results: List[Dict[str, str]] = []
        self.library_filter = "exports"

        self._build_shell()
        self._switch_tab("studio")
        self._update_ram_labels()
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
            "slow_down": bool(self.slow_down_var.get()),
            "video_speed": self.video_speed_var.get(),
            "resolution": self.resolution_var.get(),
            "voice": self.voice_var.get(),
            "tts_rate": int(self.tts_rate_var.get()),
            "bgm_vol": round(self.bgm_vol_var.get(), 2),
            "blur_top": round(self.blur_top_var.get(), 3),
            "blur_height": round(self.blur_height_var.get(), 3),
            "show_watermark": bool(self.show_watermark_var.get()),
            "watermark": self.watermark_var.get(),
            "episode": self.episode_var.get(),
            "series_title": self.series_title_var.get(),
            "thumb_style": self.thumb_style_var.get(),
            "yt_handle": self.yt_handle_var.get(),
            "gemini_key": self.gemini_key_var.get(),
            "auto_tiktok": bool(self.auto_tiktok_var.get()),
            "auto_facebook": bool(self.auto_facebook_var.get()),
        }
        try:
            self.settings_path.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        except Exception:
            pass

    def _compute_worker_budget(self) -> Tuple[int, int]:
        ram_gb = self.ram_limit_var.get()
        if ram_gb <= 4.0:
            return (2, min(self.cpu_threads, 4))
        if ram_gb <= 6.5:
            return (4, min(self.cpu_threads, 6))
        if ram_gb <= 9.5:
            return (6, min(self.cpu_threads, 10))
        return (10, min(self.cpu_threads, max(12, self.cpu_threads - 2)))

    # =========================================================================
    # SHELL: iOS Landscape Top Bar + 4 Page Containers
    # =========================================================================
    def _build_shell(self):
        # Top Navigation Bar (mirrors iPhone rotated landscape)
        topbar = ctk.CTkFrame(self, fg_color="#0A0A0C", height=58, corner_radius=0, border_width=1, border_color="#1E1E22")
        topbar.pack(fill="x", side="top")
        topbar.pack_propagate(False)

        brand_box = ctk.CTkFrame(topbar, fg_color="transparent")
        brand_box.pack(side="left", padx=18)
        ctk.CTkLabel(
            brand_box,
            text="Cua Vietsub",
            font=ctk.CTkFont(family="Segoe UI", size=20, weight="bold"),
            text_color=TEXT_PRIMARY,
        ).pack(anchor="w")
        ctk.CTkLabel(
            brand_box,
            text=f"Dịch tự động • Làm mờ sub • Lồng tiếng AI  ({self.hw_encoder_label})",
            font=ctk.CTkFont(family="Segoe UI", size=11),
            text_color=TEXT_SECONDARY,
        ).pack(anchor="w")

        # 4 iOS Tabs centered as sleek pills
        nav_pill = ctk.CTkFrame(topbar, fg_color=CARD_BG, corner_radius=14, border_width=1, border_color=CARD_BORDER)
        nav_pill.pack(side="left", padx=24, pady=8)

        self.tab_buttons: Dict[str, ctk.CTkButton] = {}
        tab_defs = [
            ("studio", "✨ Tạo Video"),
            ("browser", "▶ Douyin • Bili"),
            ("library", "📁 Thư Viện"),
            ("settings", "⚙ Cài Đặt"),
        ]
        for key, label in tab_defs:
            btn = ctk.CTkButton(
                nav_pill,
                text=label,
                width=128,
                height=34,
                corner_radius=10,
                font=ctk.CTkFont(family="Segoe UI", size=13, weight="bold"),
                fg_color="transparent",
                hover_color="#26262A",
                text_color=TEXT_SECONDARY,
                command=lambda k=key: self._switch_tab(k),
            )
            btn.pack(side="left", padx=3, pady=3)
            self.tab_buttons[key] = btn

        # Right live status + RAM pill
        right_box = ctk.CTkFrame(topbar, fg_color="transparent")
        right_box.pack(side="right", padx=16)

        self.top_ram_label = ctk.CTkLabel(
            right_box,
            text="RAM: --/-- GB",
            font=ctk.CTkFont(family="Segoe UI", size=11, weight="bold"),
            text_color=ACCENT_CYAN,
        )
        self.top_ram_label.pack(side="left", padx=(0, 10))

        self.status_pill = ctk.CTkLabel(
            right_box,
            textvariable=self.status_badge_var,
            fg_color="#1D3326",
            text_color=ACCENT_GREEN,
            corner_radius=12,
            padx=12,
            pady=4,
            font=ctk.CTkFont(family="Segoe UI", size=12, weight="bold"),
        )
        self.status_pill.pack(side="right")

        # Main Page Stack
        self.page_container = ctk.CTkFrame(self, fg_color=BG_OLED, corner_radius=0)
        self.page_container.pack(fill="both", expand=True)

        self.pages: Dict[str, ctk.CTkFrame] = {
            "studio": ctk.CTkFrame(self.page_container, fg_color=BG_OLED),
            "browser": ctk.CTkFrame(self.page_container, fg_color=BG_OLED),
            "library": ctk.CTkFrame(self.page_container, fg_color=BG_OLED),
            "settings": ctk.CTkFrame(self.page_container, fg_color=BG_OLED),
        }

        self._build_studio_page(self.pages["studio"])
        self._build_browser_page(self.pages["browser"])
        self._build_library_page(self.pages["library"])
        self._build_settings_page(self.pages["settings"])

    def _switch_tab(self, key: str):
        self.current_tab = key
        for k, frame in self.pages.items():
            if k == key:
                frame.pack(fill="both", expand=True)
            else:
                frame.pack_forget()
        for k, btn in self.tab_buttons.items():
            if k == key:
                btn.configure(fg_color=ACCENT_BLUE, text_color="#FFFFFF")
            else:
                btn.configure(fg_color="transparent", text_color=TEXT_SECONDARY)
        if key == "library":
            self._refresh_library_list()

    # =========================================================================
    # TAB 1: TẠO VIDEO (Exact iOS StudioView in Landscape 2-Column Layout!)
    # =========================================================================
    def _build_studio_page(self, parent: ctk.CTkFrame):
        body = ctk.CTkFrame(parent, fg_color="transparent")
        body.pack(fill="both", expand=True, padx=16, pady=12)
        body.grid_columnconfigure(0, weight=54)
        body.grid_columnconfigure(1, weight=46)
        body.grid_rowconfigure(0, weight=1)

        # LEFT COLUMN: 16:9 Live Preview + Video Chip + 3 iOS Source Buttons + RAM Slider
        left = ctk.CTkFrame(body, fg_color="transparent")
        left.grid(row=0, column=0, sticky="nsew", padx=(0, 10))

        # 16:9 Live Preview Card (shows real frame + frosted blur strip + matching watermark!)
        preview_card = ctk.CTkFrame(left, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        preview_card.pack(fill="x", pady=(0, 10))

        self.preview_label = ctk.CTkLabel(
            preview_card,
            text="Chọn video để xem trước 16:9\n(Thanh mờ che sub & chữ crabking vietsub sẽ hiện trực tiếp ở đây)",
            height=305,
            fg_color="#09090B",
            corner_radius=14,
            font=ctk.CTkFont(family="Segoe UI", size=13),
            text_color=TEXT_SECONDARY,
        )
        self.preview_label.pack(fill="x", padx=8, pady=(8, 6))

        prev_bar = ctk.CTkFrame(preview_card, fg_color="transparent")
        prev_bar.pack(fill="x", padx=12, pady=(0, 8))
        ctk.CTkLabel(prev_bar, textvariable=self.video_meta_var, font=ctk.CTkFont(size=12, weight="bold"), text_color=ACCENT_GREEN).pack(side="left")
        ctk.CTkButton(
            prev_bar,
            text="✋ Chỉnh vị trí sub & logo",
            height=28,
            corner_radius=14,
            fg_color="#26262A",
            hover_color="#3A3A40",
            font=ctk.CTkFont(size=12, weight="bold"),
            command=self._open_position_editor,
        ).pack(side="right")

        # 3 iOS-style Source Buttons: Từ Máy | Từ Tệp | Đã Tải
        src_row = ctk.CTkFrame(left, fg_color="transparent")
        src_row.pack(fill="x", pady=(0, 10))
        src_row.grid_columnconfigure((0, 1, 2), weight=1)

        ctk.CTkButton(
            src_row,
            text="🖼 Chọn Video",
            height=40,
            corner_radius=12,
            fg_color="#0C2D48",
            hover_color="#144269",
            text_color=ACCENT_CYAN,
            font=ctk.CTkFont(size=13, weight="bold"),
            command=self._pick_video,
        ).grid(row=0, column=0, sticky="ew", padx=(0, 6))

        ctk.CTkButton(
            src_row,
            text="📁 Chọn SRT",
            height=40,
            corner_radius=12,
            fg_color="#2E1642",
            hover_color="#41205C",
            text_color="#D8B4FE",
            font=ctk.CTkFont(size=13, weight="bold"),
            command=self._pick_srt,
        ).grid(row=0, column=1, sticky="ew", padx=3)

        ctk.CTkButton(
            src_row,
            text="⬇ Đã Tải",
            height=40,
            corner_radius=12,
            fg_color="#103622",
            hover_color="#185233",
            text_color=ACCENT_GREEN,
            font=ctk.CTkFont(size=13, weight="bold"),
            command=lambda: self._switch_tab("library"),
        ).grid(row=0, column=2, sticky="ew", padx=(6, 0))

        # Laptop RAM Limit Slider Card (Always accessible on Studio!)
        ram_card = ctk.CTkFrame(left, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color="#1E3A5F")
        ram_card.pack(fill="x", pady=(0, 10))

        r_top = ctk.CTkFrame(ram_card, fg_color="transparent")
        r_top.pack(fill="x", padx=14, pady=(10, 4))
        ctk.CTkLabel(r_top, text="⚡ Thanh kéo RAM Laptop:", font=ctk.CTkFont(size=13, weight="bold"), text_color=TEXT_PRIMARY).pack(side="left")
        self.studio_ram_badge = ctk.CTkLabel(r_top, text="", font=ctk.CTkFont(size=13, weight="bold"), text_color=ACCENT_CYAN)
        self.studio_ram_badge.pack(side="left", padx=8)
        self.studio_sys_label = ctk.CTkLabel(r_top, text="", font=ctk.CTkFont(size=11), text_color=TEXT_SECONDARY)
        self.studio_sys_label.pack(side="right")

        r_mid = ctk.CTkFrame(ram_card, fg_color="transparent")
        r_mid.pack(fill="x", padx=14, pady=(0, 6))
        ctk.CTkLabel(r_mid, text="2 GB", font=ctk.CTkFont(size=11), text_color=TEXT_SECONDARY).pack(side="left")
        ctk.CTkSlider(
            r_mid,
            from_=2.0,
            to=self.max_ram_limit_gb,
            number_of_steps=int((self.max_ram_limit_gb - 2.0) * 2),
            variable=self.ram_limit_var,
            button_color=ACCENT_CYAN,
            progress_color=ACCENT_BLUE,
            command=lambda _v: self._on_ram_slider_change(),
        ).pack(side="left", fill="x", expand=True, padx=10)
        ctk.CTkLabel(r_mid, text=f"{self.max_ram_limit_gb:.0f} GB", font=ctk.CTkFont(size=11), text_color=TEXT_SECONDARY).pack(side="right")

        r_bot = ctk.CTkFrame(ram_card, fg_color="transparent")
        r_bot.pack(fill="x", padx=14, pady=(0, 10))
        self.ram_meter = ctk.CTkProgressBar(r_bot, height=7, progress_color=ACCENT_GREEN)
        self.ram_meter.pack(side="left", fill="x", expand=True, padx=(0, 10))
        self.ram_meter.set(0.0)
        self.worker_budget_label = ctk.CTkLabel(r_bot, text="", font=ctk.CTkFont(size=11), text_color="#CBD5E1")
        self.worker_budget_label.pack(side="right")

        # Compact Live Log Card
        self.log_box = ctk.CTkTextbox(left, height=110, fg_color="#0D0D0F", border_width=1, border_color=CARD_BORDER, corner_radius=12, font=ctk.CTkFont(family="Consolas", size=11))
        self.log_box.pack(fill="both", expand=True)
        self._append_log(f"Cua Vietsub v{APP_VERSION} • {self.hw_encoder_label} • {self.cpu_threads} luồng • {self.total_ram_gb:.0f} GB RAM")

        # RIGHT COLUMN: Scrollable iOS Studio Cards
        right = ctk.CTkScrollableFrame(body, fg_color="transparent")
        right.grid(row=0, column=1, sticky="nsew", padx=(8, 0))

        # Card 1: Tiêu đề & Thumbnail (YouTube + TikTok)
        c_meta = ctk.CTkFrame(right, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        c_meta.pack(fill="x", pady=(0, 10))

        m_head = ctk.CTkFrame(c_meta, fg_color="transparent")
        m_head.pack(fill="x", padx=14, pady=(12, 8))
        ctk.CTkLabel(m_head, text="▶ Tiêu đề & Thumbnail (YouTube + TikTok)", font=ctk.CTkFont(size=13, weight="bold"), text_color=TEXT_PRIMARY).pack(side="left")
        ctk.CTkOptionMenu(
            m_head,
            values=["Tu Tiên Đỏ", "Neon Anime 3D", "Tối Giản Vàng Đen"],
            variable=self.thumb_style_var,
            width=135,
            height=26,
            fg_color="#242426",
            button_color="#2C2C2E",
            text_color=ACCENT_CYAN,
            command=lambda _v: self._save_settings(),
        ).pack(side="right")

        m_inputs = ctk.CTkFrame(c_meta, fg_color="transparent")
        m_inputs.pack(fill="x", padx=14, pady=(0, 8))
        ctk.CTkEntry(m_inputs, textvariable=self.episode_var, width=85, height=34, fg_color=INPUT_BG, border_width=0, corner_radius=10, placeholder_text="1-4").pack(side="left", padx=(0, 8))
        ctk.CTkEntry(m_inputs, textvariable=self.series_title_var, height=34, fg_color=INPUT_BG, border_width=0, corner_radius=10, placeholder_text="Tên truyện (để trống = tự tạo)").pack(side="left", fill="x", expand=True)

        m_foot = ctk.CTkFrame(c_meta, fg_color="transparent")
        m_foot.pack(fill="x", padx=14, pady=(0, 12))
        self.title_sample_lbl = ctk.CTkLabel(m_foot, text="", font=ctk.CTkFont(size=11), text_color=ACCENT_CYAN)
        self.title_sample_lbl.pack(side="left")
        ctk.CTkButton(
            m_foot,
            text="🖼 Tạo Bìa 16:9",
            width=105,
            height=28,
            corner_radius=10,
            fg_color="#1D3557",
            hover_color="#264773",
            font=ctk.CTkFont(size=11, weight="bold"),
            command=self._generate_thumbnail_now,
        ).pack(side="right")
        self.episode_var.trace_add("write", lambda *_: self._refresh_title_sample())
        self.series_title_var.trace_add("write", lambda *_: self._refresh_title_sample())
        self._refresh_title_sample()

        # Card 2: Nhập Phụ Đề SRT
        c_srt = ctk.CTkFrame(right, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        c_srt.pack(fill="x", pady=(0, 10))
        srt_top = ctk.CTkFrame(c_srt, fg_color="transparent")
        srt_top.pack(fill="x", padx=14, pady=(12, 6))
        ctk.CTkLabel(srt_top, text="💬 Nhập Phụ Đề SRT", font=ctk.CTkFont(size=13, weight="bold")).pack(side="left")
        ctk.CTkButton(srt_top, text="🔄 Đổi SRT", width=92, height=28, corner_radius=14, fg_color="#1C3D5A", hover_color="#255075", font=ctk.CTkFont(size=11, weight="bold"), command=self._pick_srt).pack(side="right")
        ctk.CTkLabel(c_srt, textvariable=self.srt_summary_var, font=ctk.CTkFont(size=12), text_color=ACCENT_GREEN, anchor="w").pack(fill="x", padx=14, pady=(0, 12))

        # Card 3: Nhúng Nhạc Nền
        c_bgm = ctk.CTkFrame(right, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        c_bgm.pack(fill="x", pady=(0, 10))
        bgm_row = ctk.CTkFrame(c_bgm, fg_color="transparent")
        bgm_row.pack(fill="x", padx=14, pady=12)
        ctk.CTkLabel(bgm_row, text="🎵 Nhúng Nhạc Nền", font=ctk.CTkFont(size=13, weight="bold")).pack(side="left")
        ctk.CTkSwitch(bgm_row, text="", variable=self.bgm_enabled_var, width=42, progress_color=ACCENT_CYAN).pack(side="right")
        ctk.CTkButton(bgm_row, text="+ Đổi nhạc", width=92, height=28, corner_radius=14, fg_color="#4C1D3D", hover_color="#692854", text_color="#F472B6", font=ctk.CTkFont(size=11, weight="bold"), command=self._pick_bgm).pack(side="right", padx=10)

        # Big iOS Cyan Action Button
        self.start_btn = ctk.CTkButton(
            right,
            text="✨ Lồng Tiếng & Ghép Đoạn (SRT Việt)",
            height=48,
            corner_radius=14,
            fg_color=ACCENT_CYAN,
            hover_color="#0EA5E9",
            text_color="#000000",
            font=ctk.CTkFont(family="Segoe UI", size=15, weight="bold"),
            command=self._start_processing,
        )
        self.start_btn.pack(fill="x", pady=(2, 10))

        # Card 4: Tiến trình 4 bước (exact iOS 4-pill progress card!)
        c_prog = ctk.CTkFrame(right, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        c_prog.pack(fill="x", pady=(0, 10))

        p_head = ctk.CTkFrame(c_prog, fg_color="transparent")
        p_head.pack(fill="x", padx=14, pady=(12, 6))
        ctk.CTkLabel(p_head, text="Tiến trình xuất GPU", font=ctk.CTkFont(size=13, weight="bold")).pack(side="left")
        ctk.CTkLabel(p_head, textvariable=self.progress_pct_var, font=ctk.CTkFont(size=13, weight="bold"), text_color=ACCENT_CYAN).pack(side="right")

        self.progress_bar = ctk.CTkProgressBar(c_prog, height=8, progress_color=ACCENT_CYAN)
        self.progress_bar.pack(fill="x", padx=14, pady=(0, 10))
        self.progress_bar.set(0.0)

        steps_row = ctk.CTkFrame(c_prog, fg_color="transparent")
        steps_row.pack(fill="x", padx=14, pady=(0, 8))
        steps_row.grid_columnconfigure((0, 1, 2, 3), weight=1)
        self.step_pills: List[ctk.CTkLabel] = []
        for idx, sname in enumerate(["1. Thoại", "2. Dịch", "3. Giọng", "4. Xuất"]):
            pill = ctk.CTkLabel(
                steps_row,
                text=sname,
                fg_color="#242426",
                text_color=TEXT_SECONDARY,
                corner_radius=10,
                height=26,
                font=ctk.CTkFont(size=11, weight="bold"),
            )
            pill.grid(row=0, column=idx, sticky="ew", padx=3)
            self.step_pills.append(pill)

        ctk.CTkLabel(c_prog, textvariable=self.progress_detail_var, font=ctk.CTkFont(size=12), text_color="#CBD5E1", anchor="w").pack(fill="x", padx=14, pady=(0, 8))

        self.stop_btn = ctk.CTkButton(
            c_prog,
            text="Dừng xử lý",
            height=34,
            corner_radius=10,
            fg_color="#451A1A",
            hover_color="#692424",
            text_color="#FCA5A5",
            font=ctk.CTkFont(size=12, weight="bold"),
            state="disabled",
            command=self._stop_processing,
        )
        self.stop_btn.pack(fill="x", padx=14, pady=(0, 12))

        # Card 5: Green Completion Card (exact iOS Done Card!)
        self.done_card = ctk.CTkFrame(right, fg_color="#0D2617", corner_radius=16, border_width=1, border_color="#1D4D30")
        self.done_card.pack(fill="x", pady=(0, 10))

        self.done_title_lbl = ctk.CTkLabel(
            self.done_card,
            text="✅ Sẵn sàng • Video xuất xong sẽ hiện nút xem nhanh tại đây",
            font=ctk.CTkFont(size=12, weight="bold"),
            text_color=ACCENT_GREEN,
            anchor="w",
        )
        self.done_title_lbl.pack(fill="x", padx=14, pady=(12, 8))

        d_grid = ctk.CTkFrame(self.done_card, fg_color="transparent")
        d_grid.pack(fill="x", padx=14, pady=(0, 12))
        d_grid.grid_columnconfigure((0, 1), weight=1)

        ctk.CTkButton(d_grid, text="▶ Xem video", height=36, corner_radius=10, fg_color=ACCENT_GREEN, hover_color="#22C55E", text_color="#000000", font=ctk.CTkFont(size=12, weight="bold"), command=self._play_last_output).grid(row=0, column=0, sticky="ew", padx=(0, 5), pady=(0, 6))
        ctk.CTkButton(d_grid, text="📂 Mở thư mục", height=36, corner_radius=10, fg_color="#2C2C2E", hover_color="#3A3A3D", font=ctk.CTkFont(size=12, weight="bold"), command=lambda: self._open_folder(self.dir_exports)).grid(row=0, column=1, sticky="ew", padx=(5, 0), pady=(0, 6))
        ctk.CTkButton(d_grid, text="🎵 Bản TikTok / FB (Outro)", height=36, corner_radius=10, fg_color="#4A1D24", hover_color="#6B2832", text_color="#FDA4AF", font=ctk.CTkFont(size=12, weight="bold"), command=self._play_last_highlight).grid(row=1, column=0, sticky="ew", padx=(0, 5))
        ctk.CTkButton(d_grid, text="📋 Copy mô tả", height=36, corner_radius=10, fg_color="#133A3E", hover_color="#1B5258", text_color=ACCENT_CYAN, font=ctk.CTkFont(size=12, weight="bold"), command=self._copy_shared_desc).grid(row=1, column=1, sticky="ew", padx=(5, 0))

    # =========================================================================
    # TAB 2: DOUYIN • BILI (Search Bili Trung, Download Link, Merge Queue 16:9)
    # =========================================================================
    def _build_browser_page(self, parent: ctk.CTkFrame):
        wrap = ctk.CTkFrame(parent, fg_color="transparent")
        wrap.pack(fill="both", expand=True, padx=16, pady=12)
        wrap.grid_columnconfigure(0, weight=62)
        wrap.grid_columnconfigure(1, weight=38)
        wrap.grid_rowconfigure(0, weight=1)

        # Left: Search Bilibili Trung + Paste Link Downloader
        left = ctk.CTkFrame(wrap, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        left.grid(row=0, column=0, sticky="nsew", padx=(0, 10))

        s_bar = ctk.CTkFrame(left, fg_color="transparent")
        s_bar.pack(fill="x", padx=14, pady=(12, 8))
        self.bili_query_var = ctk.StringVar(value="沙雕动画 合集")
        ctk.CTkEntry(s_bar, textvariable=self.bili_query_var, height=38, corner_radius=12, fg_color=INPUT_BG, border_width=0, placeholder_text="Tìm trên Bili Trung hoặc dán link BV...").pack(side="left", fill="x", expand=True, padx=(0, 8))
        ctk.CTkButton(s_bar, text="Tìm Bili", width=90, height=38, corner_radius=12, fg_color=ACCENT_PINK, hover_color="#E11D48", font=ctk.CTkFont(weight="bold"), command=self._search_bilibili).pack(side="right")

        # Topic Chips (same as iOS!)
        chips_row = ctk.CTkFrame(left, fg_color="transparent")
        chips_row.pack(fill="x", padx=14, pady=(0, 8))
        for label, zh in [
            ("Truyện 2D", "沙雕动画 合集"),
            ("3D Trung", "3D国漫 完结 合集"),
            ("Tu Tiên", "沙雕动画 修仙 系统"),
            ("Ngôn Tình", "动态漫画 校园 恋爱"),
            ("Mạt Thế", "沙雕动画 末世 重生"),
        ]:
            ctk.CTkButton(
                chips_row,
                text=label,
                height=26,
                width=82,
                corner_radius=13,
                fg_color="#1D3549",
                hover_color="#284B66",
                text_color=ACCENT_CYAN,
                font=ctk.CTkFont(size=11, weight="bold"),
                command=lambda q=zh: (self.bili_query_var.set(q), self._search_bilibili()),
            ).pack(side="left", padx=(0, 6))

        # Direct Link Downloader
        link_row = ctk.CTkFrame(left, fg_color="#101012", corner_radius=12)
        link_row.pack(fill="x", padx=14, pady=(0, 8))
        self.direct_link_var = ctk.StringVar(value="")
        ctk.CTkEntry(link_row, textvariable=self.direct_link_var, height=34, fg_color="transparent", border_width=0, placeholder_text="Dán link Bilibili (bilibili.com/video/BV...) để tải nhanh 720p...").pack(side="left", fill="x", expand=True, padx=10, pady=4)
        ctk.CTkButton(link_row, text="⬇ Tải Link", width=96, height=30, corner_radius=10, fg_color=ACCENT_GREEN, hover_color="#22C55E", text_color="#000000", font=ctk.CTkFont(size=12, weight="bold"), command=self._download_direct_bili_link).pack(side="right", padx=6, pady=4)

        self.bili_status_var = ctk.StringVar(value="Bấm Tìm Bili hoặc chọn chủ đề bên trên để tải video 720p trực tiếp.")
        ctk.CTkLabel(left, textvariable=self.bili_status_var, font=ctk.CTkFont(size=11), text_color=ACCENT_CYAN, anchor="w").pack(fill="x", padx=14, pady=(0, 6))

        self.bili_list_frame = ctk.CTkScrollableFrame(left, fg_color="#0D0D0F", corner_radius=12)
        self.bili_list_frame.pack(fill="both", expand=True, padx=14, pady=(0, 14))

        # Right: Multi-Episode Merge Queue (16:9 Normalized!)
        right = ctk.CTkFrame(wrap, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        right.grid(row=0, column=1, sticky="nsew")

        q_head = ctk.CTkFrame(right, fg_color="transparent")
        q_head.pack(fill="x", padx=14, pady=(12, 8))
        ctk.CTkLabel(q_head, text="📑 Hàng đợi ghép nhiều tập (16:9)", font=ctk.CTkFont(size=14, weight="bold")).pack(side="left")
        ctk.CTkButton(q_head, text="+ Thêm từ máy", width=105, height=28, corner_radius=10, fg_color="#242426", command=self._add_local_video_to_queue).pack(side="right")

        self.queue_scroll = ctk.CTkScrollableFrame(right, fg_color="#0D0D0F", corner_radius=12)
        self.queue_scroll.pack(fill="both", expand=True, padx=14, pady=(0, 10))

        self.merge_btn = ctk.CTkButton(
            right,
            text="🔗 Ghép tất cả (Chuẩn 16:9) & Gửi sang Studio",
            height=42,
            corner_radius=12,
            fg_color=ACCENT_GREEN,
            hover_color="#22C55E",
            text_color="#000000",
            font=ctk.CTkFont(size=13, weight="bold"),
            command=self._merge_queue_to_studio,
        )
        self.merge_btn.pack(fill="x", padx=14, pady=(0, 14))
        self._render_queue_list()

    # =========================================================================
    # TAB 3: THƯ VIỆN (Exports / TikTok / Facebook / Đã tải)
    # =========================================================================
    def _build_library_page(self, parent: ctk.CTkFrame):
        wrap = ctk.CTkFrame(parent, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        wrap.pack(fill="both", expand=True, padx=16, pady=12)

        top = ctk.CTkFrame(wrap, fg_color="transparent")
        top.pack(fill="x", padx=16, pady=(14, 10))

        self.lib_filter_btns: Dict[str, ctk.CTkButton] = {}
        for key, label in [
            ("exports", "🎬 Video đã xuất"),
            ("tiktok", "🎵 TikTok"),
            ("facebook", "📘 Facebook"),
            ("downloads", "⬇ Đã tải (Douyin/Bili)"),
        ]:
            b = ctk.CTkButton(
                top,
                text=label,
                height=34,
                corner_radius=10,
                fg_color="#242426",
                font=ctk.CTkFont(size=12, weight="bold"),
                command=lambda k=key: (setattr(self, "library_filter", k), self._refresh_library_list()),
            )
            b.pack(side="left", padx=(0, 8))
            self.lib_filter_btns[key] = b

        ctk.CTkButton(top, text="📂 Mở thư mục gốc", width=140, height=34, corner_radius=10, fg_color="#1D3557", command=lambda: self._open_folder(self.base_out_dir)).pack(side="right")

        self.lib_scroll = ctk.CTkScrollableFrame(wrap, fg_color="#0D0D0F", corner_radius=12)
        self.lib_scroll.pack(fill="both", expand=True, padx=16, pady=(0, 16))

    # =========================================================================
    # TAB 4: CÀI ĐẶT (Exact mirror of iOS Settings in 2-column landscape!)
    # =========================================================================
    def _build_settings_page(self, parent: ctk.CTkFrame):
        scroll = ctk.CTkScrollableFrame(parent, fg_color="transparent")
        scroll.pack(fill="both", expand=True, padx=16, pady=10)
        scroll.grid_columnconfigure((0, 1), weight=1)

        # Left Column Settings
        col_l = ctk.CTkFrame(scroll, fg_color="transparent")
        col_l.grid(row=0, column=0, sticky="nsew", padx=(0, 8))

        # 1. Đồng bộ Giọng nói & Video (Mặc định 0.8x!)
        s_speed = ctk.CTkFrame(col_l, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        s_speed.pack(fill="x", pady=(0, 12))
        ctk.CTkLabel(s_speed, text="ĐỒNG BỘ GIỌNG NÓI & VIDEO", font=ctk.CTkFont(size=11, weight="bold"), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16, pady=(12, 6))
        r1 = ctk.CTkFrame(s_speed, fg_color="transparent")
        r1.pack(fill="x", padx=16, pady=(0, 8))
        ctk.CTkLabel(r1, text="Giảm tốc độ video mặc định (mặc định 0.8×)", font=ctk.CTkFont(size=13)).pack(side="left")
        ctk.CTkSwitch(r1, text="", variable=self.slow_down_var, progress_color=ACCENT_CYAN, command=self._save_settings).pack(side="right")
        ctk.CTkSegmentedButton(s_speed, values=["0.6", "0.8", "0.9", "1.0"], variable=self.video_speed_var, command=lambda _v: self._save_settings()).pack(fill="x", padx=16, pady=(0, 10))
        r_res = ctk.CTkFrame(s_speed, fg_color="transparent")
        r_res.pack(fill="x", padx=16, pady=(0, 14))
        ctk.CTkLabel(r_res, text="Độ phân giải chuẩn 16:9:", font=ctk.CTkFont(size=13)).pack(side="left")
        ctk.CTkOptionMenu(r_res, values=["1280x720 (720p)", "1920x1080 (Full HD)"], variable=self.resolution_var, command=lambda _v: self._save_settings()).pack(side="right")

        # 2. Giọng đọc AI & Gemini Dịch
        s_ai = ctk.CTkFrame(col_l, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        s_ai.pack(fill="x", pady=(0, 12))
        ctk.CTkLabel(s_ai, text="GIỌNG ĐỌC AI & GEMINI DỊCH", font=ctk.CTkFont(size=11, weight="bold"), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16, pady=(12, 8))

        rv = ctk.CTkFrame(s_ai, fg_color="transparent")
        rv.pack(fill="x", padx=16, pady=(0, 8))
        ctk.CTkLabel(rv, text="Giọng đọc tiếng Việt:", font=ctk.CTkFont(size=13)).pack(side="left")
        ctk.CTkOptionMenu(rv, values=["vi-VN-NamMinhNeural", "vi-VN-HoaiMyNeural"], variable=self.voice_var, command=lambda _v: self._save_settings()).pack(side="right")

        ctk.CTkLabel(s_ai, text="Tăng tốc giọng đọc (%):", font=ctk.CTkFont(size=12), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16)
        ctk.CTkSlider(s_ai, from_=-10, to=35, number_of_steps=45, variable=self.tts_rate_var, command=lambda _v: self._save_settings()).pack(fill="x", padx=16, pady=(2, 8))

        ctk.CTkLabel(s_ai, text="Âm lượng nhạc nền / SFX gốc:", font=ctk.CTkFont(size=12), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16)
        ctk.CTkSlider(s_ai, from_=0.0, to=0.5, number_of_steps=25, variable=self.bgm_vol_var, command=lambda _v: self._save_settings()).pack(fill="x", padx=16, pady=(2, 10))

        ctk.CTkLabel(s_ai, text="Gemini API Key (tự dịch nếu SRT tiếng Trung):", font=ctk.CTkFont(size=12), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16)
        ctk.CTkEntry(s_ai, textvariable=self.gemini_key_var, show="*", height=34, fg_color=INPUT_BG, border_width=0, corner_radius=10, placeholder_text="AIza...").pack(fill="x", padx=16, pady=(4, 14))

        # Right Column Settings
        col_r = ctk.CTkFrame(scroll, fg_color="transparent")
        col_r.grid(row=0, column=1, sticky="nsew", padx=(8, 0))

        # 3. Chữ góc video (Watermark) & Thanh mờ sub
        s_wm = ctk.CTkFrame(col_r, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        s_wm.pack(fill="x", pady=(0, 12))
        ctk.CTkLabel(s_wm, text="CHỮ GÓC VIDEO (WATERMARK) & LÀM MỜ SUB", font=ctk.CTkFont(size=11, weight="bold"), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16, pady=(12, 8))
        rwm = ctk.CTkFrame(s_wm, fg_color="transparent")
        rwm.pack(fill="x", padx=16, pady=(0, 8))
        ctk.CTkLabel(rwm, text="Hiện chữ góc trên bên trái (chung mẫu chữ dịch)", font=ctk.CTkFont(size=13)).pack(side="left")
        ctk.CTkSwitch(rwm, text="", variable=self.show_watermark_var, progress_color=ACCENT_CYAN, command=self._on_overlay_change).pack(side="right")

        ctk.CTkEntry(s_wm, textvariable=self.watermark_var, height=34, fg_color=INPUT_BG, border_width=0, corner_radius=10).pack(fill="x", padx=16, pady=(0, 10))
        ctk.CTkLabel(s_wm, text="Vị trí dọc dải làm mờ (không bôi đen):", font=ctk.CTkFont(size=12), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16)
        ctk.CTkSlider(s_wm, from_=0.55, to=0.90, number_of_steps=35, variable=self.blur_top_var, command=lambda _v: self._on_overlay_change()).pack(fill="x", padx=16, pady=(2, 8))
        ctk.CTkLabel(s_wm, text="Độ cao dải làm mờ:", font=ctk.CTkFont(size=12), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16)
        ctk.CTkSlider(s_wm, from_=0.08, to=0.28, number_of_steps=20, variable=self.blur_height_var, command=lambda _v: self._on_overlay_change()).pack(fill="x", padx=16, pady=(2, 14))

        # 4. Tự động xuất TikTok & Facebook (FB chỉ còn 1 nút gạt như iOS!)
        s_pub = ctk.CTkFrame(col_r, fg_color=CARD_BG, corner_radius=16, border_width=1, border_color=CARD_BORDER)
        s_pub.pack(fill="x", pady=(0, 12))
        ctk.CTkLabel(s_pub, text="XUẤT BẢN TIKTOK & FACEBOOK (HIGHLIGHT + OUTRO)", font=ctk.CTkFont(size=11, weight="bold"), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16, pady=(12, 8))

        rt1 = ctk.CTkFrame(s_pub, fg_color="transparent")
        rt1.pack(fill="x", padx=16, pady=(0, 10))
        ctk.CTkLabel(rt1, text="Tự cắt highlight, ghép Outro 30fps cho TikTok", font=ctk.CTkFont(size=13)).pack(side="left")
        ctk.CTkSwitch(rt1, text="", variable=self.auto_tiktok_var, progress_color=ACCENT_PINK, command=self._save_settings).pack(side="right")

        rt2 = ctk.CTkFrame(s_pub, fg_color="transparent")
        rt2.pack(fill="x", padx=16, pady=(0, 10))
        ctk.CTkLabel(rt2, text="Tự cắt highlight & ghép Outro 5s cho Facebook", font=ctk.CTkFont(size=13)).pack(side="left")
        ctk.CTkSwitch(rt2, text="", variable=self.auto_facebook_var, progress_color=ACCENT_BLUE, command=self._save_settings).pack(side="right")

        ctk.CTkLabel(s_pub, text="Handle kênh YouTube gắn trên Outro & Mô tả:", font=ctk.CTkFont(size=12), text_color=TEXT_SECONDARY).pack(anchor="w", padx=16)
        ctk.CTkEntry(s_pub, textvariable=self.yt_handle_var, height=34, fg_color=INPUT_BG, border_width=0, corner_radius=10, placeholder_text="@crabking-001").pack(fill="x", padx=16, pady=(4, 14))

        ctk.CTkButton(col_r, text="💾 Lưu tất cả cài đặt", height=40, corner_radius=12, fg_color=ACCENT_BLUE, font=ctk.CTkFont(size=13, weight="bold"), command=lambda: (self._save_settings(), messagebox.showinfo("Cua Vietsub", "Đã lưu cài đặt!"))).pack(fill="x")

    # =========================================================================
    # PREVIEW RENDERING (Real Frame + Pure Blur Strip + Matching Watermark!)
    # =========================================================================
    def _load_video_preview(self, video_path: Path):
        def _worker():
            tmp_jpg = Path(tempfile.gettempdir()) / f"cua_prev_{os.getpid()}.jpg"
            try:
                dur = probe_duration(self.ffprobe_bin, video_path)
                seek_t = min(3.0, max(0.0, dur * 0.1))
                subprocess.run(
                    [
                        self.ffmpeg_bin,
                        "-y",
                        "-hide_banner",
                        "-loglevel",
                        "error",
                        "-ss",
                        f"{seek_t:.2f}",
                        "-i",
                        str(video_path),
                        "-frames:v",
                        "1",
                        "-vf",
                        "scale=640:360:force_original_aspect_ratio=decrease,pad=640:360:(ow-iw)/2:(oh-ih)/2:black",
                        str(tmp_jpg),
                    ],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=10,
                    creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
                )
                if tmp_jpg.is_file():
                    img = Image.open(tmp_jpg).convert("RGB")
                    size_str = format_size_mb(video_path.stat().st_size)
                    meta = f"✅ {video_path.name}  •  {format_clock(dur)}  •  {size_str}"
                    self.after(0, lambda: self._set_preview_base(img, meta))
            except Exception:
                pass

        threading.Thread(target=_worker, daemon=True).start()

    def _set_preview_base(self, img: Image.Image, meta: str):
        self.preview_base_img = img
        self.video_meta_var.set(meta)
        self._render_preview_overlay()

    def _render_preview_overlay(self):
        if self.preview_base_img is None:
            return
        img = self.preview_base_img.copy()
        w, h = img.size
        top_y = max(0, min(h - 24, int(h * self.blur_top_var.get())))
        bar_h = max(24, min(h - top_y, int(h * self.blur_height_var.get())))

        # Pure full-width Gaussian blur (NO black paint!)
        strip = img.crop((0, top_y, w, top_y + bar_h)).filter(ImageFilter.GaussianBlur(radius=9))
        img.paste(strip, (0, top_y))

        draw = ImageDraw.Draw(img)
        try:
            font_sub = ImageFont.truetype("arialbd.ttf", max(16, int(h * 0.052)))
            font_wm = ImageFont.truetype("arialbd.ttf", max(14, int(h * 0.044)))
        except Exception:
            font_sub = ImageFont.load_default()
            font_wm = ImageFont.load_default()

        def draw_outlined(text: str, xy: Tuple[int, int], font, anchor="lt"):
            x, y = xy
            for dx in (-2, -1, 0, 1, 2):
                for dy in (-2, -1, 0, 1, 2):
                    if dx or dy:
                        draw.text((x + dx, y + dy), text, font=font, fill="white", anchor=anchor)
            draw.text((x, y), text, font=font, fill="black", anchor=anchor)

        draw_outlined("Phụ đề tiếng Việt sẽ hiện ở đây", (w // 2, top_y + bar_h // 2), font_sub, anchor="mm")
        if self.show_watermark_var.get() and self.watermark_var.get().strip():
            draw_outlined(self.watermark_var.get().strip(), (14, 12), font_wm, anchor="lt")

        self.preview_ctk_img = ctk.CTkImage(light_image=img, dark_image=img, size=(540, 304))
        self.preview_label.configure(image=self.preview_ctk_img, text="")

    def _on_overlay_change(self):
        self._save_settings()
        self._render_preview_overlay()

    def _open_position_editor(self):
        win = ctk.CTkToplevel(self)
        win.title("Chỉnh vị trí sub & logo")
        win.geometry("460x260")
        win.configure(fg_color=CARD_BG)
        win.grab_set()
        ctk.CTkLabel(win, text="Chỉnh vị trí dải làm mờ (không bôi đen) & logo", font=ctk.CTkFont(size=14, weight="bold")).pack(pady=(16, 12))
        ctk.CTkLabel(win, text="Vị trí dọc:", text_color=TEXT_SECONDARY).pack(anchor="w", padx=20)
        ctk.CTkSlider(win, from_=0.55, to=0.90, number_of_steps=35, variable=self.blur_top_var, command=lambda _v: self._on_overlay_change()).pack(fill="x", padx=20, pady=(2, 10))
        ctk.CTkLabel(win, text="Độ cao khung mờ:", text_color=TEXT_SECONDARY).pack(anchor="w", padx=20)
        ctk.CTkSlider(win, from_=0.08, to=0.28, number_of_steps=20, variable=self.blur_height_var, command=lambda _v: self._on_overlay_change()).pack(fill="x", padx=20, pady=(2, 16))
        ctk.CTkButton(win, text="Xong", width=120, fg_color=ACCENT_CYAN, text_color="#000000", font=ctk.CTkFont(weight="bold"), command=win.destroy).pack()

    # =========================================================================
    # RESOURCE MONITOR & RAM SLIDER
    # =========================================================================
    def _on_ram_slider_change(self):
        self._update_ram_labels()
        self._save_settings()

    def _update_ram_labels(self):
        limit_gb = round(self.ram_limit_var.get(), 1)
        tts_w, ff_t = self._compute_worker_budget()
        self.studio_ram_badge.configure(text=f"{limit_gb:.1f} / {self.total_ram_gb:.0f} GB")
        self.worker_budget_label.configure(text=f"{tts_w} luồng TTS • {ff_t} luồng FFmpeg")

    def _schedule_resource_poll(self):
        try:
            vm = psutil.virtual_memory()
            used_gb = vm.used / (1024**3)
            app_mb = self.process_handle.memory_info().rss / (1024**2)
            cpu_pct = psutil.cpu_percent(interval=None)
            limit_gb = max(2.0, self.ram_limit_var.get())

            self.top_ram_label.configure(text=f"RAM: {used_gb:.1f}/{self.total_ram_gb:.0f} GB • CPU: {cpu_pct:.0f}%")
            self.studio_sys_label.configure(text=f"Đang dùng: {used_gb:.1f} GB (App: {app_mb:.0f} MB)")
            ratio = min(1.0, used_gb / max(1.0, self.total_ram_gb))
            self.ram_meter.set(ratio)
            if used_gb >= limit_gb:
                self.ram_meter.configure(progress_color=ACCENT_RED)
            elif ratio >= 0.72:
                self.ram_meter.configure(progress_color=ACCENT_YELLOW)
            else:
                self.ram_meter.configure(progress_color=ACCENT_GREEN)
        except Exception:
            pass
        self.after(1000, self._schedule_resource_poll)

    # =========================================================================
    # HELPERS & PICKERS
    # =========================================================================
    def _refresh_title_sample(self):
        ep = self.episode_var.get().strip() or "1"
        name = self.series_title_var.get().strip() or "Tự tạo theo nội dung"
        wm = self.watermark_var.get().strip() or "crabking vietsub"
        self.title_sample_lbl.configure(text=f"Mẫu: Tập {ep} | {name[:24]} | {wm}")

    def _append_log(self, msg: str):
        ts = time.strftime("%H:%M:%S")
        self.log_box.insert("end", f"[{ts}] {msg}\n")
        self.log_box.see("end")

    def _log_safe(self, msg: str):
        self.after(0, lambda: self._append_log(msg))

    def _set_step_ui(self, step_idx: int, detail: str, prog: float):
        def _upd():
            self.progress_detail_var.set(detail)
            self.progress_pct_var.set(f"{int(max(0.0, min(1.0, prog)) * 100)}%")
            self.progress_bar.set(max(0.0, min(1.0, prog)))
            for i, pill in enumerate(self.step_pills):
                if i < step_idx:
                    pill.configure(fg_color="#103622", text_color=ACCENT_GREEN)
                elif i == step_idx:
                    pill.configure(fg_color="#123854", text_color=ACCENT_CYAN)
                else:
                    pill.configure(fg_color="#242426", text_color=TEXT_SECONDARY)

        self.after(0, _upd)

    def _open_folder(self, folder: Path):
        folder.mkdir(parents=True, exist_ok=True)
        if os.name == "nt":
            os.startfile(str(folder))

    def _open_file(self, path: Optional[Path]):
        if path and path.is_file() and os.name == "nt":
            os.startfile(str(path))
        else:
            messagebox.showinfo("Thông báo", "Chưa có video để mở.")

    def _pick_video(self):
        p = filedialog.askopenfilename(title="Chọn video gốc", filetypes=[("Video", "*.mp4 *.mov *.mkv *.avi *.webm"), ("All", "*.*")])
        if p:
            vp = Path(p)
            self.video_path_var.set(str(vp))
            self._append_log(f"Đã chọn video: {vp.name}")
            self._load_video_preview(vp)

    def _pick_srt(self):
        p = filedialog.askopenfilename(title="Chọn file phụ đề SRT", filetypes=[("SRT", "*.srt"), ("All", "*.*")])
        if p:
            sp = Path(p)
            self.srt_path_var.set(str(sp))
            segs = parse_srt_file(sp)
            is_zh = contains_chinese(" ".join(s.text for s in segs[:8]))
            lang_tag = "🇨🇳 Trung (sẽ tự dịch)" if is_zh else "🇻🇳 Việt (bỏ qua dịch, chỉ lồng tiếng)"
            self.srt_summary_var.set(f"{sp.name} — {len(segs)} câu • {lang_tag}")
            self._append_log(f"Đã nạp SRT: {sp.name} ({len(segs)} câu)")

    def _pick_bgm(self):
        p = filedialog.askopenfilename(title="Chọn nhạc nền", filetypes=[("Audio", "*.mp3 *.wav *.m4a *.aac"), ("All", "*.*")])
        if p:
            self.bgm_path_var.set(p)
            self.bgm_enabled_var.set(True)
            self._append_log(f"Đã chọn nhạc nền: {Path(p).name}")

    def _generate_thumbnail_now(self):
        if self.preview_base_img is None:
            messagebox.showinfo("Chưa có video", "Hãy chọn video trước để tạo ảnh bìa 1280×720.")
            return
        thumb = self.preview_base_img.resize((1280, 720), Image.Resampling.LANCZOS)
        draw = ImageDraw.Draw(thumb)
        try:
            f_big = ImageFont.truetype("arialbd.ttf", 64)
            f_ep = ImageFont.truetype("arialbd.ttf", 52)
        except Exception:
            f_big = f_ep = ImageFont.load_default()
        title_txt = (self.series_title_var.get().strip() or "CUA VIETSUB").upper()[:32]
        ep_txt = f"TẬP {self.episode_var.get().strip() or '1'}"
        for dx in (-4, 0, 4):
            for dy in (-4, 0, 4):
                if dx or dy:
                    draw.text((640 + dx, 580 + dy), title_txt, font=f_big, fill="black", anchor="mm")
                    draw.text((1120 + dx, 70 + dy), ep_txt, font=f_ep, fill="black", anchor="mm")
        draw.text((640, 580), title_txt, font=f_big, fill="#FFD60A", anchor="mm")
        draw.text((1120, 70), ep_txt, font=f_ep, fill="#FF2D55", anchor="mm")
        out_thumb = self.dir_exports / f"Thumb_{time.strftime('%Y%m%d_%H%M%S')}.jpg"
        thumb.save(out_thumb, quality=92)
        self._append_log(f"Đã tạo ảnh bìa 1280x720: {out_thumb.name}")
        self._open_file(out_thumb)

    def _play_last_output(self):
        self._open_file(self.last_output_video)

    def _play_last_highlight(self):
        self._open_file(self.last_tiktok_video or self.last_facebook_video)

    def _copy_shared_desc(self):
        txt = self.last_shared_desc or f"Tập {self.episode_var.get()} | {self.series_title_var.get()} | {self.watermark_var.get()}\nXem full trên kênh YouTube {self.yt_handle_var.get()}"
        self.clipboard_clear()
        self.clipboard_append(txt)
        self._append_log("Đã copy tiêu đề & mô tả vào Clipboard.")

    # =========================================================================
    # TAB 2 LOGIC: BILI SEARCH, DOWNLOAD & 16:9 MERGE QUEUE
    # =========================================================================
    def _search_bilibili(self):
        q = self.bili_query_var.get().strip()
        if not q:
            return
        self.bili_status_var.set(f"Đang tìm '{q}' trên Bilibili Trung Quốc...")

        def _worker():
            try:
                res = fetch_bilibili_search(q)
                self.after(0, lambda: self._populate_bili_results(res))
            except Exception as e:
                self.after(0, lambda: self.bili_status_var.set(f"Lỗi tìm Bili: {e}"))

        threading.Thread(target=_worker, daemon=True).start()

    def _populate_bili_results(self, items: List[Dict[str, str]]):
        self.bili_results = items
        for w in self.bili_list_frame.winfo_children():
            w.destroy()
        self.bili_status_var.set(f"Tìm thấy {len(items)} video trên Bili Trung. Bấm Tải & Chọn để thêm vào hàng đợi ghép!")
        for it in items:
            row = ctk.CTkFrame(self.bili_list_frame, fg_color=CARD_ELEVATED, corner_radius=12)
            row.pack(fill="x", pady=4, padx=4)
            info = ctk.CTkFrame(row, fg_color="transparent")
            info.pack(side="left", fill="x", expand=True, padx=10, pady=8)
            ctk.CTkLabel(info, text=it["title"][:68], font=ctk.CTkFont(size=12, weight="bold"), anchor="w").pack(fill="x")
            ctk.CTkLabel(info, text=f"{it['bvid']} • Thời lượng: {it['duration']} • {it['author']}", font=ctk.CTkFont(size=11), text_color=TEXT_SECONDARY, anchor="w").pack(fill="x")
            ctk.CTkButton(
                row,
                text="⬇ Tải & Chọn",
                width=102,
                height=32,
                corner_radius=10,
                fg_color=ACCENT_GREEN,
                hover_color="#22C55E",
                text_color="#000000",
                font=ctk.CTkFont(size=11, weight="bold"),
                command=lambda b=it["bvid"], t=it["title"]: self._download_bili_item(b, t),
            ).pack(side="right", padx=10)

    def _download_direct_bili_link(self):
        link = self.direct_link_var.get().strip()
        if not link:
            return
        self._download_bili_item(link, "")

    def _download_bili_item(self, bvid_or_url: str, fallback_title: str):
        self.bili_status_var.set(f"Đang tải MP4 720p từ Bili Trung ({bvid_or_url[:24]})...")

        def _worker():
            try:
                urls, title = resolve_bilibili_mp4(bvid_or_url)
                safe_name = re.sub(r'[\\/:*?"<>|]+', "_", (title or fallback_title or "Bili"))[:50]
                out_file = self.dir_downloads / f"{safe_name}_{int(time.time())}.mp4"
                ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
                headers = {"User-Agent": ua, "Referer": "https://www.bilibili.com/", "Origin": "https://www.bilibili.com"}
                ok = False
                for u in urls:
                    try:
                        with requests.get(u, headers=headers, stream=True, timeout=60) as r:
                            r.raise_for_status()
                            with open(out_file, "wb") as f:
                                for chunk in r.iter_content(chunk_size=1024 * 256):
                                    if chunk:
                                        f.write(chunk)
                        if out_file.is_file() and out_file.stat().st_size > 8192:
                            ok = True
                            break
                    except Exception:
                        continue
                if not ok:
                    raise RuntimeError("Không tải được luồng MP4 từ các máy chủ Bilibili.")
                self.after(0, lambda: self._on_bili_downloaded(out_file, title or fallback_title))
            except Exception as e:
                self.after(0, lambda: self.bili_status_var.set(f"Lỗi tải Bili: {e}"))

        threading.Thread(target=_worker, daemon=True).start()

    def _on_bili_downloaded(self, path: Path, title: str):
        self.queue_clips.append(QueueClip(title=title, url=path))
        self._render_queue_list()
        self.bili_status_var.set(f"✅ Đã tải #{len(self.queue_clips)}: {path.name}")
        self._append_log(f"Đã tải Bili Trung vào hàng đợi: {path.name}")

    def _add_local_video_to_queue(self):
        paths = filedialog.askopenfilenames(title="Chọn các tập video để ghép 16:9", filetypes=[("Video", "*.mp4 *.mov *.mkv"), ("All", "*.*")])
        for p in paths:
            vp = Path(p)
            self.queue_clips.append(QueueClip(title=vp.stem, url=vp))
        self._render_queue_list()

    def _render_queue_list(self):
        for w in self.queue_scroll.winfo_children():
            w.destroy()
        if not self.queue_clips:
            ctk.CTkLabel(self.queue_scroll, text="Chưa có tập nào.\nTải từ Bili Trung hoặc bấm '+ Thêm từ máy' để ghép nhiều tập về chuẩn 16:9.", text_color=TEXT_SECONDARY, justify="center").pack(pady=40)
            return
        for idx, clip in enumerate(self.queue_clips):
            row = ctk.CTkFrame(self.queue_scroll, fg_color=CARD_ELEVATED, corner_radius=10)
            row.pack(fill="x", pady=4, padx=4)
            ctk.CTkLabel(row, text=f"#{idx + 1}  {clip.title[:34]}", font=ctk.CTkFont(size=12, weight="bold"), anchor="w").pack(side="left", padx=10, pady=8, fill="x", expand=True)
            ctk.CTkButton(row, text="✕", width=28, height=26, fg_color="#3A1D1D", hover_color="#5C2828", command=lambda i=idx: (self.queue_clips.pop(i), self._render_queue_list())).pack(side="right", padx=6)

    def _merge_queue_to_studio(self):
        if not self.queue_clips:
            messagebox.showinfo("Hàng đợi trống", "Hãy tải hoặc thêm ít nhất 1 video vào hàng đợi.")
            return
        if len(self.queue_clips) == 1:
            vp = self.queue_clips[0].url
            self.video_path_var.set(str(vp))
            self._load_video_preview(vp)
            self._switch_tab("studio")
            return

        self.merge_btn.configure(state="disabled", text="Đang ghép chuẩn 16:9 (1280×720)...")

        def _worker():
            try:
                _, ff_t = self._compute_worker_budget()
                out_merged = self.dir_downloads / f"Ghep_{len(self.queue_clips)}_Tap_16x9_{int(time.time())}.mp4"
                ff_args: List[str] = ["-threads", str(ff_t)]
                parts = []
                concat_in = []
                for i, c in enumerate(self.queue_clips):
                    ff_args += ["-i", str(c.url)]
                    parts.append(f"[{i}:v]scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720:(ow-iw)/2:(oh-ih)/2:black,fps=30,setsar=1[v{i}]")
                    parts.append(f"[{i}:a]aresample=44100,aformat=channel_layouts=stereo[a{i}]")
                    concat_in.append(f"[v{i}][a{i}]")
                fc = ";".join(parts) + f";{''.join(concat_in)}concat=n={len(self.queue_clips)}:v=1:a=1[vout][aout]"
                ff_args += ["-filter_complex", fc, "-map", "[vout]", "-map", "[aout]", "-c:v", self.hw_encoder, "-b:v", "2200k", "-r", "30", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", str(out_merged)]
                cmd = [self.ffmpeg_bin, "-y", "-hide_banner", "-loglevel", "error"] + ff_args
                res = subprocess.run(cmd, capture_output=True, text=True, creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0)
                if res.returncode != 0:
                    raise RuntimeError(res.stderr[-220:])

                def _done():
                    self.merge_btn.configure(state="normal", text="🔗 Ghép tất cả (Chuẩn 16:9) & Gửi sang Studio")
                    self.video_path_var.set(str(out_merged))
                    self._load_video_preview(out_merged)
                    self._append_log(f"✅ Đã ghép {len(self.queue_clips)} tập chuẩn 16:9: {out_merged.name}")
                    self._switch_tab("studio")

                self.after(0, _done)
            except Exception as e:
                self.after(0, lambda: (self.merge_btn.configure(state="normal", text="🔗 Ghép tất cả (Chuẩn 16:9) & Gửi sang Studio"), messagebox.showerror("Lỗi ghép video", str(e))))

        threading.Thread(target=_worker, daemon=True).start()

    # =========================================================================
    # TAB 3 LOGIC: LIBRARY
    # =========================================================================
    def _refresh_library_list(self):
        folder_map = {
            "exports": self.dir_exports,
            "tiktok": self.dir_tiktok,
            "facebook": self.dir_facebook,
            "downloads": self.dir_downloads,
        }
        for k, b in self.lib_filter_btns.items():
            b.configure(fg_color=ACCENT_BLUE if k == self.library_filter else "#242426")
        for w in self.lib_scroll.winfo_children():
            w.destroy()

        target = folder_map[self.library_filter]
        files = sorted([p for p in target.glob("*.mp4")], key=lambda p: p.stat().st_mtime, reverse=True)
        if not files:
            ctk.CTkLabel(self.lib_scroll, text="Chưa có video nào trong mục này.", text_color=TEXT_SECONDARY).pack(pady=40)
            return
        for f in files:
            row = ctk.CTkFrame(self.lib_scroll, fg_color=CARD_ELEVATED, corner_radius=12)
            row.pack(fill="x", pady=4, padx=6)
            st = f.stat()
            info = ctk.CTkFrame(row, fg_color="transparent")
            info.pack(side="left", fill="x", expand=True, padx=12, pady=8)
            ctk.CTkLabel(info, text=f.name, font=ctk.CTkFont(size=13, weight="bold"), anchor="w").pack(fill="x")
            ctk.CTkLabel(info, text=f"{format_size_mb(st.st_size)}  •  {time.strftime('%d/%m/%Y %H:%M', time.localtime(st.st_mtime))}", font=ctk.CTkFont(size=11), text_color=TEXT_SECONDARY, anchor="w").pack(fill="x")

            ctk.CTkButton(row, text="▶ Xem", width=72, height=30, corner_radius=9, fg_color=ACCENT_GREEN, text_color="#000000", font=ctk.CTkFont(size=11, weight="bold"), command=lambda p=f: self._open_file(p)).pack(side="right", padx=(4, 10))
            ctk.CTkButton(row, text="✨ Đưa vào Studio", width=118, height=30, corner_radius=9, fg_color="#1D3557", font=ctk.CTkFont(size=11, weight="bold"), command=lambda p=f: (self.video_path_var.set(str(p)), self._load_video_preview(p), self._switch_tab("studio"))).pack(side="right", padx=4)
            ctk.CTkButton(row, text="🗑", width=34, height=30, corner_radius=9, fg_color="#3A1D1D", command=lambda p=f: (p.unlink(missing_ok=True), self._refresh_library_list())).pack(side="right", padx=4)

    # =========================================================================
    # MAIN RENDER PIPELINE (16:9 + Pure Full-Width Blur + Matching Watermark + 30fps CFR)
    # =========================================================================
    def _stop_processing(self):
        self.cancel_event.set()
        if self.active_proc and self.active_proc.poll() is None:
            try:
                self.active_proc.terminate()
            except Exception:
                pass
        self._log_safe("Đã gửi lệnh dừng xử lý.")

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
        self.status_badge_var.set("Đang chạy")
        self.status_pill.configure(fg_color="#3D2B10", text_color=ACCENT_YELLOW)

        threading.Thread(target=self._run_pipeline_worker, args=(v_path, s_path), daemon=True).start()

    def _run_ffmpeg(self, args: List[str], total_sec: float, base_prog: float, weight: float, step_idx: int, label: str):
        cmd = [self.ffmpeg_bin, "-y", "-hide_banner", "-loglevel", "error", "-progress", "pipe:1"] + args
        self._log_safe(f"FFmpeg: {label}")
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
                    sec = int(line.split("=", 1)[1].strip()) / 1_000_000.0
                    frac = min(1.0, max(0.0, sec / max(1.0, total_sec)))
                    self._set_step_ui(step_idx, f"{label} ({int(frac * 100)}%)", base_prog + frac * weight)
                except Exception:
                    pass
        _, err = proc.communicate()
        self.active_proc = None
        if proc.returncode != 0:
            raise RuntimeError(f"FFmpeg lỗi ({label}): {err.strip()[-240:]}")

    def _run_pipeline_worker(self, video_path: Path, srt_path: Path):
        tmp_dir = Path(tempfile.mkdtemp(prefix="cuavietsub_win_"))
        try:
            tts_workers, ff_threads = self._compute_worker_budget()
            ram_limit_gb = self.ram_limit_var.get()
            speed = float(self.video_speed_var.get()) if self.slow_down_var.get() else 1.0
            is_fhd = "1920x1080" in self.resolution_var.get()
            out_w, out_h = (1920, 1080) if is_fhd else (1280, 720)
            voice = self.voice_var.get()
            tts_rate = int(self.tts_rate_var.get())
            bgm_vol = float(self.bgm_vol_var.get())
            blur_top = float(self.blur_top_var.get())
            blur_h = float(self.blur_height_var.get())
            wm_text = self.watermark_var.get().strip()
            show_wm = bool(self.show_watermark_var.get())

            self._set_step_ui(0, "Bước 1/4: Đọc phụ đề SRT...", 0.05)
            segments = parse_srt_file(srt_path)
            if not segments:
                raise RuntimeError("File SRT không có câu thoại hợp lệ.")

            if contains_chinese(" ".join(s.text for s in segments[:10])) and self.gemini_key_var.get().strip():
                segments = translate_segments_gemini(
                    segments,
                    self.gemini_key_var.get(),
                    lambda m: self._set_step_ui(1, m, 0.14),
                    self.cancel_event,
                )

            scale_factor = 1.0 / max(0.5, min(1.0, speed))
            scaled_segs = [SrtSegment(s.index, s.start * scale_factor, s.end * scale_factor, s.text) for s in segments]

            self._set_step_ui(2, f"Bước 3/4: Lồng tiếng AI {len(scaled_segs)} câu ({tts_workers} luồng)...", 0.20)
            tts_dir = tmp_dir / "tts"
            tts_dir.mkdir(exist_ok=True)
            wav_clips: List[Tuple[SrtSegment, Path]] = []

            def _gen_one(seg: SrtSegment):
                if self.cancel_event.is_set():
                    return None
                while psutil.virtual_memory().used / (1024**3) > ram_limit_gb and not self.cancel_event.is_set():
                    gc.collect()
                    time.sleep(0.35)
                mp3_p = tts_dir / f"seg_{seg.index:05d}.mp3"
                return (seg, mp3_p) if synthesize_tts_sync(seg.text, voice, tts_rate, mp3_p) else None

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
                    self._set_step_ui(2, f"Bước 3/4: Lồng tiếng AI ({done_cnt}/{len(scaled_segs)} câu)...", 0.20 + 0.30 * (done_cnt / max(1, len(scaled_segs))))

            wav_clips.sort(key=lambda x: x[0].index)

            src_dur = probe_duration(self.ffprobe_bin, video_path)
            target_dur = max(src_dur * scale_factor, (scaled_segs[-1].end + 1.0) if scaled_segs else 1.0)
            master_dub_wav = tmp_dir / "master_dub.wav"

            batch_wavs: List[Path] = []
            for b_idx in range(0, len(wav_clips), 40):
                chunk = wav_clips[b_idx : b_idx + 40]
                b_out = tmp_dir / f"dub_batch_{b_idx}.wav"
                ff_args: List[str] = ["-f", "lavfi", "-t", f"{target_dur:.2f}", "-i", "anullsrc=r=44100:cl=stereo"]
                f_parts = []
                mix_labels = ["[0:a]"]
                for i, (seg, mp3_p) in enumerate(chunk, 1):
                    ff_args += ["-i", str(mp3_p)]
                    delay_ms = max(0, int(seg.start * 1000))
                    f_parts.append(f"[{i}:a]aresample=44100,adelay={delay_ms}|{delay_ms}[a{i}]")
                    mix_labels.append(f"[a{i}]")
                f_str = ";".join(f_parts) + f";{''.join(mix_labels)}amix=inputs={len(mix_labels)}:duration=first:normalize=0[aout]"
                ff_args += ["-filter_complex", f_str, "-map", "[aout]", "-ar", "44100", "-ac", "2", str(b_out)]
                self._run_ffmpeg(ff_args, target_dur, 0.50, 0.08 / max(1, math.ceil(len(wav_clips) / 40)), 2, f"Trộn giọng đợt {b_idx // 40 + 1}")
                batch_wavs.append(b_out)

            if len(batch_wavs) == 1:
                shutil.copy2(batch_wavs[0], master_dub_wav)
            elif len(batch_wavs) > 1:
                ff_args = []
                for bw in batch_wavs:
                    ff_args += ["-i", str(bw)]
                labels = "".join(f"[{i}:a]" for i in range(len(batch_wavs)))
                ff_args += ["-filter_complex", f"{labels}amix=inputs={len(batch_wavs)}:duration=first:normalize=0[aout]", "-map", "[aout]", "-ar", "44100", "-ac", "2", str(master_dub_wav)]
                self._run_ffmpeg(ff_args, target_dur, 0.58, 0.04, 2, "Gộp âm thanh tổng")
            else:
                self._run_ffmpeg(["-f", "lavfi", "-t", f"{target_dur:.2f}", "-i", "anullsrc=r=44100:cl=stereo", str(master_dub_wav)], target_dur, 0.58, 0.02, 2, "Tạo track trống")

            # Step 4: Render 16:9 30fps CFR with Pure Full-Width Blur + Matching Watermark + GPU
            ass_path = tmp_dir / "subs.ass"
            build_ass_subtitle(scaled_segs, ass_path, out_w, out_h, blur_top, blur_h, wm_text, show_wm)

            bar_y = max(0, min(out_h - 36, int(out_h * blur_top)))
            bar_h_px = max(36, min(out_h - bar_y, int(out_h * blur_h)))
            v_chain = (
                f"[0:v]setpts={scale_factor:.4f}*PTS,"
                f"scale={out_w}:{out_h}:force_original_aspect_ratio=decrease,"
                f"pad={out_w}:{out_h}:(ow-iw)/2:(oh-ih)/2:black,fps=30,split[vbase][vblur];"
                f"[vblur]crop=iw:{bar_h_px}:0:{bar_y},boxblur=18:2[blurred];"
                f"[vbase][blurred]overlay=0:{bar_y},ass='{escape_ffmpeg_path(ass_path)}'[vout]"
            )
            atempo = max(0.5, min(1.0, speed))
            a_filter = (
                f"[0:a]atempo={atempo:.3f},volume={bgm_vol:.2f}[bgm];"
                f"[1:a]volume=1.0[dub];"
                f"[bgm][dub]amix=inputs=2:duration=longest:normalize=0[aout]"
            )

            stamp = time.strftime("%Y%m%d_%H%M%S")
            out_main = self.dir_exports / f"{video_path.stem}_Vietsub_16x9_{stamp}.mp4"

            enc_args = ["-c:v", self.hw_encoder]
            if self.hw_encoder == "h264_nvenc":
                enc_args += ["-preset", "p4", "-b:v", "3500k" if is_fhd else "2000k", "-maxrate", "4500k" if is_fhd else "2600k"]
            elif self.hw_encoder == "h264_qsv":
                enc_args += ["-preset", "fast", "-b:v", "3500k" if is_fhd else "2000k"]
            else:
                enc_args += ["-preset", "veryfast", "-crf", "22", "-threads", str(ff_threads)]

            self._run_ffmpeg(
                [
                    "-threads", str(ff_threads),
                    "-i", str(video_path),
                    "-i", str(master_dub_wav),
                    "-filter_complex", f"{v_chain};{a_filter}",
                    "-map", "[vout]", "-map", "[aout]",
                    *enc_args, "-r", "30", "-pix_fmt", "yuv420p",
                    "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart",
                    str(out_main),
                ],
                target_dur,
                0.62,
                0.28,
                3,
                f"Bước 4/4: Xuất GPU 16:9 ({self.hw_encoder})",
            )
            self.last_output_video = out_main

            # Shared Highlight + Outro for TikTok & Facebook (30fps CFR)
            hl_dur = target_dur if target_dur <= 600.0 else min(target_dur * 0.65, 540.0)
            outro_path = self.app_dir / "crabking_outro.mp4"
            if (self.auto_tiktok_var.get() or self.auto_facebook_var.get()) and outro_path.is_file():
                out_tt = self.dir_tiktok / f"{video_path.stem}_TikTok_Outro_{stamp}.mp4"
                self._run_ffmpeg(
                    [
                        "-threads", str(ff_threads),
                        "-t", f"{hl_dur:.2f}", "-i", str(out_main),
                        "-i", str(outro_path),
                        "-filter_complex",
                        (
                            f"[0:v]scale={out_w}:{out_h}:force_original_aspect_ratio=decrease,pad={out_w}:{out_h}:(ow-iw)/2:(oh-ih)/2:black,fps=30,setsar=1[v0];"
                            f"[1:v]scale={out_w}:{out_h}:force_original_aspect_ratio=decrease,pad={out_w}:{out_h}:(ow-iw)/2:(oh-ih)/2:black,fps=30,setsar=1[v1];"
                            "[0:a]aresample=44100,aformat=channel_layouts=stereo[a0];"
                            "[1:a]aresample=44100,aformat=channel_layouts=stereo[a1];"
                            "[v0][a0][v1][a1]concat=n=2:v=1:a=1[vout][aout]"
                        ),
                        "-map", "[vout]", "-map", "[aout]",
                        *enc_args, "-r", "30", "-pix_fmt", "yuv420p",
                        "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart",
                        str(out_tt),
                    ],
                    hl_dur + 5.0,
                    0.90,
                    0.09,
                    3,
                    "Ghép bản Highlight + Outro 30fps (TikTok / FB)",
                )
                self.last_tiktok_video = out_tt
                if self.auto_facebook_var.get():
                    out_fb = self.dir_facebook / f"{video_path.stem}_FB_Outro_{stamp}.mp4"
                    shutil.copy2(out_tt, out_fb)
                    self.last_facebook_video = out_fb

            self.last_shared_desc = (
                f"Tập {self.episode_var.get().strip() or '1'} | {self.series_title_var.get().strip() or video_path.stem} | {wm_text}\n"
                f"Xem full trên kênh YouTube {self.yt_handle_var.get().strip() or '@crabking-001'}!"
            )

            self._set_step_ui(4, f"✅ Xong rồi! Đã lưu: {out_main.name}", 1.0)
            self._log_safe(f"HOÀN TẤT: {out_main}")
            self.after(0, lambda: self.done_title_lbl.configure(text=f"✅ Xong rồi! Đã lưu vào Videos → CuaVietsub ({out_main.name})"))
        except Exception as exc:
            self._set_step_ui(3, f"❌ Lỗi: {exc}", 0.0)
            self._log_safe(f"LỖI: {exc}")
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)
            gc.collect()
            self.is_running = False
            self.after(0, self._restore_idle_ui)

    def _restore_idle_ui(self):
        self.start_btn.configure(state="normal")
        self.stop_btn.configure(state="disabled")
        self.status_badge_var.set("Sẵn sàng")
        self.status_pill.configure(fg_color="#1D3326", text_color=ACCENT_GREEN)


if __name__ == "__main__":
    app = CuaVietsubDesktopApp()
    app.mainloop()
