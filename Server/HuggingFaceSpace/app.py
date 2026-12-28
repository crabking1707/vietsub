import os, uuid, re, base64, shutil, asyncio, subprocess
from pathlib import Path
import httpx
from fastapi import FastAPI, Request, UploadFile, File, Form, HTTPException
from fastapi.responses import Response, FileResponse
from pydantic import BaseModel

# ZeroGPU helper (safe on both ZeroGPU and regular CPU/GPU servers)
try:
    import spaces
    GPU_DECORATOR = spaces.GPU(duration=120)
except Exception:
    def GPU_DECORATOR(fn):
        return fn

def detect_gpu():
    try:
        out = subprocess.run(
            ["nvidia-smi", "--query-gpu=name", "--format=csv,noheader"],
            capture_output=True, text=True, timeout=3
        )
        if out.returncode == 0 and out.stdout.strip():
            return True, out.stdout.strip().splitlines()[0]
    except Exception:
        pass
    if os.environ.get("SPACES_ZERO_GPU", "").lower() in ("1", "true"):
        return False, "Hugging Face ZeroGPU (Gradio 6)"
    return False, "Hugging Face Space 24/7 (2 vCPU • 16GB RAM)"

HAS_CUDA, GPU_NAME = detect_gpu()
try:
    NVENC_CHECK = subprocess.run(
        ["ffmpeg", "-hide_banner", "-encoders"],
        capture_output=True, text=True, timeout=5
    )
    HAS_NVENC = HAS_CUDA and ("h264_nvenc" in NVENC_CHECK.stdout)
except Exception:
    HAS_NVENC = False

WHISPER_MODEL_NAME = "large-v3-turbo" if HAS_CUDA else os.environ.get("WHISPER_MODEL", "base")
_whisper_model = None

def get_whisper():
    global _whisper_model
    if _whisper_model is None:
        from faster_whisper import WhisperModel
        _whisper_model = WhisperModel(
            WHISPER_MODEL_NAME,
            device="cuda" if HAS_CUDA else "cpu",
            compute_type="float16" if HAS_CUDA else "int8",
            cpu_threads=max(2, os.cpu_count() or 2)
        )
    return _whisper_model

api_app = FastAPI(title="CuaVietsub Turbo 24/7 API")
WORK_ROOT = Path("/tmp/cuavietsub_hf")
WORK_ROOT.mkdir(parents=True, exist_ok=True)
JOBS = {}

class TTSRequest(BaseModel):
    text: str
    voice: str = "vi-VN-HoaiMyNeural"
    rate: str = "+6%"
    pitch: str = "+0Hz"

@api_app.get("/health")
async def health():
    return {
        "status": "ok",
        "gpu": GPU_NAME,
        "nvenc": HAS_NVENC,
        "whisper": WHISPER_MODEL_NAME,
        "mode": "CuaVietsub 24/7 Turbo (720p 30fps • 4x12MB • 48x TTS)"
    }

@api_app.post("/tts")
async def tts(req: TTSRequest):
    import edge_tts
    text = req.text.strip()
    if not text:
        raise HTTPException(status_code=400, detail="Empty text")
    out_mp3 = WORK_ROOT / f"tts_{uuid.uuid4().hex}.mp3"
    try:
        comm = edge_tts.Communicate(text=text, voice=req.voice, rate=req.rate, pitch=req.pitch)
        await comm.save(str(out_mp3))
        return Response(content=out_mp3.read_bytes(), media_type="audio/mpeg")
    finally:
        out_mp3.unlink(missing_ok=True)

def normalize_names(text: str) -> str:
    for k, v in [
        ("汉北塔", "Hàn Bối Tháp"), ("韩贝塔", "Hàn Bối Tháp"),
        ("方源", "Phương Nguyên"), ("起源", "Phương Nguyên"),
        ("白凝冰", "Bạch Ngưng Băng"), ("白色冰", "Bạch Ngưng Băng"),
    ]:
        text = text.replace(k, v)
    return text.strip()

async def translate_batch_gemini(client: httpx.AsyncClient, lines, api_key: str):
    if not api_key:
        return await translate_batch_google(client, lines)
    numbered = "\n".join(f"{i+1}. {t}" for i, t in enumerate(lines))
    prompt = (
        "Dịch sát nghĩa, tự nhiên, đúng bối cảnh review hoạt hình/truyện Trung Quốc sang tiếng Việt. "
        "Chuyển tên nhân vật/địa danh sang Hán-Việt chuẩn (VD: 汉北塔->Hàn Bối Tháp, 方源/起源->Phương Nguyên, 白凝冰/白色冰->Bạch Ngưng Băng). "
        "Trả về ĐÚNG số dòng đánh số 1., 2., ... không giải thích thêm:\n" + numbered
    )
    for model in ("gemini-2.5-flash", "gemini-2.0-flash"):
        try:
            r = await client.post(
                f"https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent?key={api_key}",
                json={"contents": [{"parts": [{"text": prompt}]}], "generationConfig": {"temperature": 0.2}},
                timeout=45.0
            )
            if r.status_code == 200:
                txt = r.json()["candidates"][0]["content"]["parts"][0]["text"]
                parsed = {}
                for row in txt.splitlines():
                    m = re.match(r"^\s*(\d+)[\.\)\:\-]\s*(.+)$", row.strip())
                    if m:
                        parsed[int(m.group(1)) - 1] = normalize_names(m.group(2))
                if len(parsed) >= max(1, int(len(lines) * 0.7)):
                    return [parsed.get(i, lines[i]) for i in range(len(lines))]
        except Exception:
            pass
    return await translate_batch_google(client, lines)

async def translate_batch_google(client: httpx.AsyncClient, lines):
    out = []
    for t in lines:
        try:
            r = await client.get(
                "https://translate.googleapis.com/translate_a/single",
                params={"client": "gtx", "sl": "auto", "tl": "vi", "dt": "t", "q": t},
                timeout=12.0
            )
            if r.status_code == 200:
                vi = "".join(part[0] for part in r.json()[0] if part and part[0])
                out.append(normalize_names(vi))
                continue
        except Exception:
            pass
        out.append(normalize_names(t))
    return out

async def translate_all_parallel(segments, api_key: str):
    batch_size = 50 if api_key else 15
    batches = [segments[i:i+batch_size] for i in range(0, len(segments), batch_size)]
    sem = asyncio.Semaphore(12)
    async with httpx.AsyncClient() as client:
        async def run_one(b):
            async with sem:
                return await translate_batch_gemini(client, [s["source"] for s in b], api_key)
        results = await asyncio.gather(*(run_one(b) for b in batches))
    flat = [x for sub in results for x in sub]
    for s, vi in zip(segments, flat):
        s["vi"] = vi
    return segments

async def synthesize_all_48x(segments, out_dir: Path, voice: str, rate: str, pitch: str):
    import edge_tts
    sem = asyncio.Semaphore(48)
    async def one(idx, seg):
        txt = seg["vi"].strip()
        if not txt:
            return
        mp3 = out_dir / f"seg_{idx}.mp3"
        async with sem:
            for _ in range(2):
                try:
                    comm = edge_tts.Communicate(text=txt, voice=voice, rate=rate, pitch=pitch)
                    await comm.save(str(mp3))
                    if mp3.exists() and mp3.stat().st_size > 200:
                        seg["audio_path"] = str(mp3)
                        return
                except Exception:
                    await asyncio.sleep(0.3)
    await asyncio.gather(*(one(i, s) for i, s in enumerate(segments)))
    return segments

def fmt_ass_time(sec: float) -> str:
    sec = max(0.0, sec)
    h = int(sec // 3600)
    m = int((sec % 3600) // 60)
    s = int(sec % 60)
    cs = min(99, int(round((sec - int(sec)) * 100)))
    return f"{h}:{m:02d}:{s:02d}.{cs:02d}"

def write_ass(segments, ass_path: Path, width: int, height: int, blur_top: float, blur_height: float):
    margin_v = max(20, int(height * (1.0 - blur_top - blur_height * 0.85)))
    font_size = max(24, int(height * 0.048))
    header = (
        "[Script Info]\nScriptType: v4.00+\n"
        f"PlayResX: {width}\nPlayResY: {height}\nScaledBorderAndShadow: yes\n\n"
        "[V4+ Styles]\n"
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
        f"Style: Default,DejaVu Sans,{font_size},&H00FFFFFF,&H0000FFFF,&H00000000,&HAA000000,-1,0,0,0,100,100,0,0,1,3,1,2,48,48,{margin_v},1\n\n"
        "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
    )
    lines = [header]
    for s in segments:
        txt = s["vi"].replace("\\", " ").replace("{", "(").replace("}", ")").replace("\n", " ")
        if txt.strip():
            lines.append(f"Dialogue: 0,{fmt_ass_time(s['start'])},{fmt_ass_time(s['end'])},Default,,0,0,0,,{txt}\n")
    ass_path.write_text("".join(lines), encoding="utf-8")

def transcribe_whisper(media_path: str, source_lang: str):
    lang = source_lang.split("-")[0] if source_lang else "zh"
    segs_gen, _ = get_whisper().transcribe(
        media_path, language=lang, beam_size=1, vad_filter=True, condition_on_previous_text=False,
        vad_parameters=dict(min_silence_duration_ms=350)
    )
    return [{"start": float(s.start), "end": float(s.end), "source": s.text.strip(), "vi": ""} for s in segs_gen if s.text.strip()]

@api_app.post("/hybrid/audio_pipeline")
async def hybrid_audio_pipeline(
    audio: UploadFile = File(...),
    gemini_api_key: str = Form(""),
    voice: str = Form("vi-VN-HoaiMyNeural"),
    rate: str = Form("+6%"),
    pitch: str = Form("+0Hz"),
    source_lang: str = Form("zh-CN"),
):
    job_dir = WORK_ROOT / f"hybrid_{uuid.uuid4().hex[:8]}"
    job_dir.mkdir(parents=True, exist_ok=True)
    try:
        in_audio = job_dir / "in.m4a"
        with open(in_audio, "wb") as f:
            shutil.copyfileobj(audio.file, f)
        segs = await asyncio.to_thread(transcribe_whisper, str(in_audio), source_lang)
        segs = await translate_all_parallel(segs, gemini_api_key.strip())
        segs = await synthesize_all_48x(segs, job_dir, voice, rate, pitch)
        resp_items = []
        for s in segs:
            b64 = ""
            ap = s.get("audio_path")
            if ap and os.path.exists(ap):
                b64 = base64.b64encode(Path(ap).read_bytes()).decode("ascii")
            resp_items.append({"start": s["start"], "end": s["end"], "source": s["source"], "vi": s["vi"], "audio_b64": b64})
        return {"segments": resp_items}
    finally:
        shutil.rmtree(job_dir, ignore_errors=True)

def build_dub_track_ffmpeg(segments, total_dur: float, dub_wav: Path, work_dir: Path):
    valid = [s for s in segments if s.get("audio_path") and os.path.exists(s["audio_path"])]
    if not valid:
        subprocess.run(["ffmpeg", "-y", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo", "-t", f"{total_dur:.2f}", str(dub_wav)], check=True, capture_output=True)
        return
    sub_wavs = []
    batch = 70
    for bi in range(0, len(valid), batch):
        part = valid[bi:bi+batch]
        out_part = work_dir / f"dub_part_{bi}.wav"
        cmd = ["ffmpeg", "-y", "-f", "lavfi", "-t", f"{total_dur:.2f}", "-i", "anullsrc=r=44100:cl=stereo"]
        fc = []
        mix_labels = ["[0:a]"]
        for k, s in enumerate(part, start=1):
            cmd += ["-i", s["audio_path"]]
            delay_ms = max(0, int(s["start"] * 1000))
            fc.append(f"[{k}:a]aresample=44100,adelay={delay_ms}|{delay_ms}[d{k}]")
            mix_labels.append(f"[d{k}]")
        fc.append("".join(mix_labels) + f"amix=inputs={len(mix_labels)}:duration=first:normalize=0[aout]")
        cmd += ["-filter_complex", ";".join(fc), "-map", "[aout]", "-ac", "2", "-ar", "44100", str(out_part)]
        subprocess.run(cmd, check=True, capture_output=True)
        sub_wavs.append(out_part)
    if len(sub_wavs) == 1:
        shutil.move(str(sub_wavs[0]), str(dub_wav))
    else:
        cmd = ["ffmpeg", "-y"]
        for w in sub_wavs:
            cmd += ["-i", str(w)]
        inputs = "".join(f"[{i}:a]" for i in range(len(sub_wavs)))
        cmd += ["-filter_complex", f"{inputs}amix=inputs={len(sub_wavs)}:duration=longest:normalize=0[aout]", "-map", "[aout]", "-ac", "2", "-ar", "44100", str(dub_wav)]
        subprocess.run(cmd, check=True, capture_output=True)

async def run_full_turbo_job(job_id: str, params: dict):
    job = JOBS[job_id]
    jdir = Path(job["dir"])
    in_mp4 = jdir / "input.mp4"
    out_mp4 = jdir / "output.mp4"
    try:
        job.update(progress=0.10, message="Server 24/7 đang tách thoại Whisper...")
        segs = await asyncio.to_thread(transcribe_whisper, str(in_mp4), params["source_lang"])
        job.update(progress=0.38, message=f"Đang dịch song song {len(segs)} câu...")
        segs = await translate_all_parallel(segs, params["gemini_api_key"])
        job.update(progress=0.56, message=f"Đang tạo giọng 48 luồng ({len(segs)} câu)...")
        segs = await synthesize_all_48x(segs, jdir, params["voice"], params["rate"], params["pitch"])

        job.update(progress=0.74, message="Đang xuất video 720p 30fps siêu tốc...")
        probe = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", str(in_mp4)],
            capture_output=True, text=True
        )
        total_dur = float(probe.stdout.strip() or "60.0")
        target_h = 1080 if params["full_hd"] else 720
        target_w = 1920 if params["full_hd"] else 1280

        dub_wav = jdir / "dub_full.wav"
        await asyncio.to_thread(build_dub_track_ffmpeg, segs, total_dur, dub_wav, jdir)

        ass_file = jdir / "subs.ass"
        write_ass(segs, ass_file, target_w, target_h, params["blur_top"], params["blur_height"])

        bar_y = int(target_h * params["blur_top"])
        bar_h = int(target_h * params["blur_height"])
        bar_x = int(target_w * 0.08)
        bar_w = int(target_w * 0.84)
        wm = params["watermark"].replace(":", "\\:").replace("'", "")
        vf_parts = [
            f"scale={target_w}:{target_h}:force_original_aspect_ratio=decrease,pad={target_w}:{target_h}:(ow-iw)/2:(oh-ih)/2,fps=30",
            f"drawbox=x={bar_x}:y={bar_y}:w={bar_w}:h={bar_h}:color=0x0D0F17@0.92:t=fill",
            f"ass='{ass_file.as_posix()}'"
        ]
        if wm:
            vf_parts.append(f"drawtext=text='{wm}':x=28:y=22:fontsize={int(target_h*0.042)}:fontcolor=white:borderw=2:bordercolor=black@0.8")
        vf = ",".join(vf_parts)

        bgm_vol = max(0.0, min(1.0, params["bgm_volume"]))
        af = f"[0:a]volume={bgm_vol:.2f}[bgm];[1:a]volume=1.15[dub];[bgm][dub]amix=inputs=2:duration=first:normalize=0[aout]"
        vcodec = ["-c:v", "h264_nvenc", "-preset", "p1", "-rc", "vbr", "-cq", "25", "-b:v", "1500k", "-maxrate", "2200k"] if HAS_NVENC else ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "24", "-threads", "0"]
        cmd = [
            "ffmpeg", "-y", "-i", str(in_mp4), "-i", str(dub_wav),
            "-filter_complex", af, "-vf", vf,
            "-map", "0:v:0", "-map", "[aout]", *vcodec,
            "-c:a", "aac", "-b:a", "128k", "-ar", "44100",
            "-movflags", "+faststart", str(out_mp4)
        ]
        await asyncio.to_thread(subprocess.run, cmd, check=True, capture_output=True)
        job["segments"] = [{"start": s["start"], "end": s["end"], "source": s["source"], "vi": s["vi"]} for s in segs]
        job["output"] = str(out_mp4)
        job.update(state="done", progress=1.0, message="Hoàn tất 720p 30fps trên Server 24/7!")
    except Exception as e:
        job.update(state="error", error=str(e), message=f"Lỗi: {e}")

@api_app.post("/turbo/upload_chunk_raw")
async def turbo_upload_chunk_raw(
    request: Request,
    upload_id: str,
    chunk_index: int,
    total_chunks: int,
):
    safe_id = re.sub(r"[^a-zA-Z0-9_-]", "", upload_id)[:32]
    if not safe_id:
        raise HTTPException(status_code=400, detail="Invalid upload_id")
    udir = WORK_ROOT / f"upload_{safe_id}"
    udir.mkdir(parents=True, exist_ok=True)
    part_path = udir / f"part_{chunk_index:05d}.bin"
    with open(part_path, "wb") as f:
        async for chunk_bytes in request.stream():
            if chunk_bytes:
                f.write(chunk_bytes)
    return {"ok": True, "upload_id": safe_id, "chunk_index": chunk_index, "total_chunks": total_chunks}

@api_app.post("/turbo/start_chunked_json")
async def turbo_start_chunked_json(request: Request):
    data = await request.json()
    safe_id = re.sub(r"[^a-zA-Z0-9_-]", "", str(data.get("upload_id", "")))[:32]
    total_chunks = int(data.get("total_chunks", 0))
    udir = WORK_ROOT / f"upload_{safe_id}"
    if not safe_id or not udir.exists():
        raise HTTPException(status_code=404, detail="Upload session not found")
    job_id = uuid.uuid4().hex[:10]
    jdir = WORK_ROOT / f"job_{job_id}"
    jdir.mkdir(parents=True, exist_ok=True)
    in_mp4 = jdir / "input.mp4"
    try:
        with open(in_mp4, "wb") as out_f:
            for idx in range(total_chunks):
                part_path = udir / f"part_{idx:05d}.bin"
                if not part_path.exists():
                    raise HTTPException(status_code=400, detail=f"Missing chunk {idx}")
                with open(part_path, "rb") as pf:
                    shutil.copyfileobj(pf, out_f, length=1024 * 1024)
    finally:
        shutil.rmtree(udir, ignore_errors=True)
    JOBS[job_id] = {"state": "running", "progress": 0.05, "message": "Đã ghép video xong, bắt đầu xử lý...", "dir": str(jdir), "segments": [], "output": ""}
    params = {
        "gemini_api_key": str(data.get("gemini_api_key", "")).strip(),
        "watermark": str(data.get("watermark", "Cua vietsub")).strip(),
        "voice": str(data.get("voice", "vi-VN-HoaiMyNeural")),
        "rate": str(data.get("rate", "+6%")),
        "pitch": str(data.get("pitch", "+0Hz")),
        "source_lang": str(data.get("source_lang", "zh-CN")),
        "bgm_volume": float(data.get("bgm_volume", 0.16)),
        "blur_top": float(data.get("blur_top", 0.79)),
        "blur_height": float(data.get("blur_height", 0.145)),
        "full_hd": str(data.get("full_hd", "0")) == "1",
    }
    asyncio.create_task(run_full_turbo_job(job_id, params))
    return {"job_id": job_id}

@api_app.post("/hybrid/audio_pipeline_raw")
async def hybrid_audio_pipeline_raw(
    request: Request,
    gemini_api_key: str = "",
    voice: str = "vi-VN-HoaiMyNeural",
    rate: str = "+6%",
    pitch: str = "+0Hz",
    source_lang: str = "zh-CN",
):
    job_dir = WORK_ROOT / f"hybrid_{uuid.uuid4().hex[:8]}"
    job_dir.mkdir(parents=True, exist_ok=True)
    try:
        in_audio = job_dir / "in.m4a"
        with open(in_audio, "wb") as f:
            async for chunk_bytes in request.stream():
                if chunk_bytes:
                    f.write(chunk_bytes)
        segs = await asyncio.to_thread(transcribe_whisper, str(in_audio), source_lang)
        segs = await translate_all_parallel(segs, gemini_api_key.strip())
        segs = await synthesize_all_48x(segs, job_dir, voice, rate, pitch)
        resp_items = []
        for s in segs:
            b64 = ""
            ap = s.get("audio_path")
            if ap and os.path.exists(ap):
                b64 = base64.b64encode(Path(ap).read_bytes()).decode("ascii")
            resp_items.append({"start": s["start"], "end": s["end"], "source": s["source"], "vi": s["vi"], "audio_b64": b64})
        return {"segments": resp_items}
    finally:
        shutil.rmtree(job_dir, ignore_errors=True)

@api_app.post("/turbo/upload_chunk")
async def turbo_upload_chunk(
    upload_id: str = Form(...),
    chunk_index: int = Form(...),
    total_chunks: int = Form(...),
    chunk: UploadFile = File(...),
):
    safe_id = re.sub(r"[^a-zA-Z0-9_-]", "", upload_id)[:32]
    if not safe_id:
        raise HTTPException(status_code=400, detail="Invalid upload_id")
    udir = WORK_ROOT / f"upload_{safe_id}"
    udir.mkdir(parents=True, exist_ok=True)
    part_path = udir / f"part_{chunk_index:05d}.bin"
    with open(part_path, "wb") as f:
        while True:
            buf = await chunk.read(1024 * 1024)
            if not buf:
                break
            f.write(buf)
    return {"ok": True, "upload_id": safe_id, "chunk_index": chunk_index, "total_chunks": total_chunks}

@api_app.post("/turbo/start_chunked")
async def turbo_start_chunked(
    upload_id: str = Form(...),
    total_chunks: int = Form(...),
    gemini_api_key: str = Form(""),
    watermark: str = Form("Cua vietsub"),
    voice: str = Form("vi-VN-HoaiMyNeural"),
    rate: str = Form("+6%"),
    pitch: str = Form("+0Hz"),
    source_lang: str = Form("zh-CN"),
    bgm_volume: float = Form(0.16),
    blur_top: float = Form(0.79),
    blur_height: float = Form(0.145),
    full_hd: str = Form("0"),
):
    safe_id = re.sub(r"[^a-zA-Z0-9_-]", "", upload_id)[:32]
    udir = WORK_ROOT / f"upload_{safe_id}"
    if not udir.exists():
        raise HTTPException(status_code=404, detail="Upload session not found")
    job_id = uuid.uuid4().hex[:10]
    jdir = WORK_ROOT / f"job_{job_id}"
    jdir.mkdir(parents=True, exist_ok=True)
    in_mp4 = jdir / "input.mp4"
    try:
        with open(in_mp4, "wb") as out_f:
            for idx in range(total_chunks):
                part_path = udir / f"part_{idx:05d}.bin"
                if not part_path.exists():
                    raise HTTPException(status_code=400, detail=f"Missing chunk {idx}")
                with open(part_path, "rb") as pf:
                    shutil.copyfileobj(pf, out_f, length=1024 * 1024)
    finally:
        shutil.rmtree(udir, ignore_errors=True)
    JOBS[job_id] = {"state": "running", "progress": 0.05, "message": "Đã ghép video xong, bắt đầu xử lý...", "dir": str(jdir), "segments": [], "output": ""}
    params = {
        "gemini_api_key": gemini_api_key.strip(), "watermark": watermark.strip(),
        "voice": voice, "rate": rate, "pitch": pitch, "source_lang": source_lang,
        "bgm_volume": float(bgm_volume), "blur_top": float(blur_top),
        "blur_height": float(blur_height), "full_hd": full_hd == "1"
    }
    asyncio.create_task(run_full_turbo_job(job_id, params))
    return {"job_id": job_id}

@api_app.post("/turbo/submit")
async def turbo_submit(
    video: UploadFile = File(...),
    gemini_api_key: str = Form(""),
    watermark: str = Form("Cua vietsub"),
    voice: str = Form("vi-VN-HoaiMyNeural"),
    rate: str = Form("+6%"),
    pitch: str = Form("+0Hz"),
    source_lang: str = Form("zh-CN"),
    bgm_volume: float = Form(0.16),
    blur_top: float = Form(0.79),
    blur_height: float = Form(0.145),
    full_hd: str = Form("0"),
):
    job_id = uuid.uuid4().hex[:10]
    jdir = WORK_ROOT / f"job_{job_id}"
    jdir.mkdir(parents=True, exist_ok=True)
    in_mp4 = jdir / "input.mp4"
    with open(in_mp4, "wb") as f:
        shutil.copyfileobj(video.file, f)
    JOBS[job_id] = {"state": "running", "progress": 0.05, "message": "Đã nhận video...", "dir": str(jdir), "segments": [], "output": ""}
    params = {
        "gemini_api_key": gemini_api_key.strip(), "watermark": watermark.strip(),
        "voice": voice, "rate": rate, "pitch": pitch, "source_lang": source_lang,
        "bgm_volume": float(bgm_volume), "blur_top": float(blur_top),
        "blur_height": float(blur_height), "full_hd": full_hd == "1"
    }
    asyncio.create_task(run_full_turbo_job(job_id, params))
    return {"job_id": job_id}

@api_app.get("/turbo/status/{job_id}")
async def turbo_status(job_id: str):
    if job_id not in JOBS:
        raise HTTPException(status_code=404, detail="Job not found")
    j = JOBS[job_id]
    return {"state": j["state"], "progress": j["progress"], "message": j["message"], "error": j.get("error", "")}

@api_app.get("/turbo/segments/{job_id}")
async def turbo_segments(job_id: str):
    if job_id not in JOBS:
        raise HTTPException(status_code=404, detail="Job not found")
    return JOBS[job_id].get("segments", [])

@api_app.get("/turbo/download/{job_id}")
async def turbo_download(job_id: str):
    if job_id not in JOBS or not os.path.exists(JOBS[job_id].get("output", "")):
        raise HTTPException(status_code=404, detail="Output not ready")
    return FileResponse(JOBS[job_id]["output"], media_type="video/mp4", filename=f"cuavietsub_{job_id}.mp4")

@GPU_DECORATOR
def check_status():
    return f"✅ Đang chạy ổn định • Phần cứng: {GPU_NAME} • Whisper: {WHISPER_MODEL_NAME}"

import gradio as gr

with gr.Blocks(title="CuaVietsub Turbo 24/7") as demo:
    gr.Markdown(
        f"""
        ## ⚡ CuaVietsub Turbo 24/7 Server đang hoạt động!
        - **Phần cứng:** {GPU_NAME}
        - **Whisper:** {WHISPER_MODEL_NAME}
        - **Tốc độ:** Tải song song 4 luồng × 12 MB • TTS 48 luồng • Dịch 12 luồng
        - Dán link Space này vào **CuaVietsub → Cài Đặt → Tăng Tốc Siêu Tốc**.
        """
    )
    btn = gr.Button("Kiểm tra trạng thái Server")
    out = gr.Textbox(label="Trạng thái")
    btn.click(fn=check_status, outputs=out)

# Khởi chạy trực tiếp qua Gradio (tránh Errno 98) và định tuyến thẳng các API
# (/health, /tts, /hybrid/*, /turbo/*) sang api_app ở tầng ASGI để bỏ qua bộ lọc CSRF 403 của Gradio 6!
if __name__ == "__main__":
    demo.queue()
    try:
        g_app, _, _ = demo.launch(server_name="0.0.0.0", prevent_thread_lock=True)
    except TypeError:
        g_app, _, _ = demo.launch(prevent_thread_lock=True)
    try:
        if g_app.middleware_stack is None:
            g_app.middleware_stack = g_app.build_middleware_stack()
        _orig_stack = g_app.middleware_stack

        async def _cua_asgi_router(scope, receive, send):
            if scope.get("type") == "http":
                p = scope.get("path", "")
                if p == "/health" or p == "/tts" or p.startswith("/turbo/") or p.startswith("/hybrid/"):
                    return await api_app(scope, receive, send)
            return await _orig_stack(scope, receive, send)

        g_app.middleware_stack = _cua_asgi_router
        print("[BOOT] Bypassed Gradio 6 CSRF for /health, /tts, /hybrid/*, /turbo/*!", flush=True)
    except Exception as _re:
        print(f"[BOOT] Warning wrapping ASGI stack: {_re}", flush=True)
    if hasattr(demo, "block_thread"):
        demo.block_thread()
    else:
        import time
        while True:
            time.sleep(3600)
