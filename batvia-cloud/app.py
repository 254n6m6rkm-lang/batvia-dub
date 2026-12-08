"""Batvia Cloud: bounded single-owner inference and consent-gated telephone relay.

Run one worker behind HTTPS. No public anonymous inference. Media is temporary.
The telephone relay is turn-based (not a simultaneous GSM interceptor).
"""
import asyncio
import functools
import hmac
import json
import logging
import os
import re
import secrets
import shutil
import subprocess
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from pathlib import Path
from urllib.parse import urlsplit

from fastapi import Depends, FastAPI, Header, HTTPException, Request
from fastapi.responses import FileResponse, Response
from pydantic import BaseModel

LOG = logging.getLogger("batvia")
ROOT = Path(os.environ.get("BATVIA_DATA", "/data/jobs"))
TOKEN = os.environ.get("BATVIA_API_TOKEN", "")
PUBLIC = os.environ.get("BATVIA_PUBLIC_URL", "").rstrip("/")
SID = os.environ.get("TWILIO_ACCOUNT_SID", "")
TW_TOKEN = os.environ.get("TWILIO_AUTH_TOKEN", "")
CALLER = os.environ.get("TWILIO_FROM_NUMBER", "")
ALLOWED = {x.strip() for x in os.environ.get("BATVIA_ALLOWED_NUMBERS", "").split(",") if x.strip()}
MAX_BYTES = 200 * 1024 * 1024
MAX_VIDEO = 300
TTL = 3600
LANGS = {"tr", "en"}
POOL = ThreadPoolExecutor(max_workers=1, thread_name_prefix="batvia-inference")
LOCK = threading.RLock()
JOBS = {}
CALLS = {}
MODELS = None
READY = False
MODEL_ERROR = False

def telephony_ready():
    parsed = urlsplit(PUBLIC)
    return bool(SID and TW_TOKEN and CALLER and ALLOWED and parsed.scheme == "https"
                and parsed.hostname and not parsed.username and not parsed.password
                and not parsed.path and not parsed.query and not parsed.fragment)

def run(*args, timeout=120):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, check=False)
    if result.returncode:
        raise ValueError("Medya işlenemedi")
    return result.stdout

def ff(*args, timeout=120):
    return run("ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", *map(str,args), timeout=timeout)

def duration(path):
    value = json.loads(run("ffprobe","-v","error","-show_entries","format=duration","-of","json",str(path)))
    return float(value["format"]["duration"])

def ensure_models():
    global MODELS
    if MODELS is not None:
        return MODELS
    import torch
    from faster_whisper import WhisperModel
    from chatterbox.mtl_tts import ChatterboxMultilingualTTS
    from argostranslate import package, translate
    device = os.environ.get("BATVIA_DEVICE","cuda")
    if device == "cuda" and not torch.cuda.is_available():
        raise RuntimeError("CUDA GPU unavailable")
    installed = {(x.from_code,x.to_code) for x in package.get_installed_packages()}
    missing = {("tr","en"),("en","tr")} - installed
    if missing:
        package.update_package_index()
        options = package.get_available_packages()
        for source,target in missing:
            item = next((p for p in options if p.from_code == source and p.to_code == target),None)
            if item is None:
                raise RuntimeError("Missing translation package")
            package.install_from_path(item.download())
    whisper = WhisperModel(os.environ.get("BATVIA_WHISPER","small"), device=device,
                           compute_type="float16" if device=="cuda" else "int8")
    speech = ChatterboxMultilingualTTS.from_pretrained(device=device)
    MODELS = (whisper,speech,translate)
    return MODELS

def authorize(authorization: str = Header(default="")):
    if len(TOKEN) < 32 or not hmac.compare_digest(authorization.encode(), ("Bearer "+TOKEN).encode()):
        raise HTTPException(401,"Yetkisiz bağlantı")

def lang(code):
    if code not in LANGS:
        raise HTTPException(400,"Desteklenen diller Türkçe ve İngilizce")
    return code

def pair(source,target):
    lang(source); lang(target)
    if source == target:
        raise HTTPException(400,"Kaynak ve hedef dil farklı olmalı")

def snapshot(job):
    return {k:job[k] for k in ("id","state","progress","message")}

def change(job, **values):
    with LOCK:
        job.update(values)

def alive(job):
    if job["cancel"]:
        raise InterruptedError("İptal edildi")

def clean():
    now=time.time()
    with LOCK:
        for ident,job in list(JOBS.items()):
            if job["state"] in ("done","failed","cancelled") and now-job["created"]>TTL:
                shutil.rmtree(job["dir"],ignore_errors=True)
                JOBS.pop(ident,None)
        for ident,call in list(CALLS.items()):
            if call["state"]=="ended" and now-call["created"]>TTL and not call["busy"]:
                shutil.rmtree(call["dir"],ignore_errors=True)
                CALLS.pop(ident,None)

def occupied():
    return any(x["state"] in ("uploading","queued","running") for x in JOBS.values()) or any(
        x["state"]!="ended" or x["busy"] for x in CALLS.values())

async def store_body(request, path, limit):
    length=request.headers.get("content-length")
    if length:
        try:
            if int(length)>limit: raise HTTPException(413,"Dosya çok büyük")
        except ValueError: raise HTTPException(400,"Geçersiz dosya")
    total=0
    with path.open("wb") as stream:
        async for part in request.stream():
            total+=len(part)
            if total>limit: raise HTTPException(413,"Dosya çok büyük")
            stream.write(part)
    if total<100: raise HTTPException(400,"Dosya boş")

def recognize(audio, source):
    whisper,_,_=ensure_models()
    segments,_=whisper.transcribe(str(audio), language=source, vad_filter=True, beam_size=3,
                                 condition_on_previous_text=False)
    return [(float(s.start),float(s.end),s.text.strip()) for s in segments if s.text.strip()]

def translated(text, source, target):
    _,_,translator=ensure_models()
    result=translator.translate(text,source,target).strip()
    if not result: raise ValueError("Çeviri üretilemedi")
    return result

def clone(text, target, reference, output):
    import torch
    import torchaudio
    _,speech,_=ensure_models()
    with torch.inference_mode():
        audio=speech.generate(text,language_id=target,audio_prompt_path=str(reference))
    if audio.numel()==0 or not torch.isfinite(audio).all():
        raise ValueError("Ses üretilemedi")
    torchaudio.save(str(output),audio.detach().cpu(),speech.sr)

def reference_from(audio,segments,reference):
    start=max(0,segments[0][0])
    # Choose up to ten seconds of the original speaker, without using external voices.
    end=min(duration(audio),start+10)
    if end-start<1: raise ValueError("Ses örneği çok kısa")
    ff("-ss",f"{start:.3f}","-i",audio,"-t",f"{end-start:.3f}","-ac","1","-ar","24000",reference)

def atempo(ratio):
    parts=[]
    while ratio>2: parts.append("atempo=2"); ratio/=2
    while ratio<0.5: parts.append("atempo=0.5"); ratio*=2
    parts.append(f"atempo={ratio:.5f}")
    return ",".join(parts)

def render_video(job):
    import numpy as np
    import wave
    folder=job["dir"]; source=folder/"source"; audio=folder/"source.wav"
    try:
        change(job,state="running",progress=4,message="Videodan ses çıkarılıyor")
        length=duration(source)
        if not 1<=length<=MAX_VIDEO: raise ValueError("Video 1–300 saniye olmalı")
        ff("-i",source,"-vn","-ac","1","-ar","24000",audio)
        alive(job)
        change(job,progress=15,message="Konuşma algılanıyor")
        segments=recognize(audio,job["source"])
        if not segments: raise ValueError("Konuşma bulunamadı")
        if len(segments)>150: raise ValueError("Video çok fazla konuşma parçası içeriyor")
        reference=folder/"reference.wav"; reference_from(audio,segments,reference)
        timeline=np.zeros(int(length*24000)+1,dtype=np.float32)
        for idx,(start,end,text) in enumerate(segments):
            alive(job)
            start=max(0,start); end=min(length,end)
            if end<=start: continue
            change(job,progress=20+int(70*idx/len(segments)),message=f"Ses klonlanıyor {idx+1}/{len(segments)}")
            target=translated(text,job["source"],job["target"])
            generated=folder/"generated.wav"; fitted=folder/"fitted.raw"
            clone(target,job["target"],reference,generated)
            ratio=duration(generated)/(end-start)
            ff("-i",generated,"-af",atempo(max(0.5,min(8,ratio)))+",apad","-t",f"{end-start:.4f}",
               "-ac","1","-ar","24000","-f","f32le",fitted)
            data=np.fromfile(fitted,dtype="<f4")
            offset=int(start*24000); count=min(len(data),len(timeline)-offset)
            if count>0: timeline[offset:offset+count]+=data[:count]
        alive(job)
        peak=max(1,float(np.max(np.abs(timeline))))
        wavefile=folder/"dub.wav"
        with wave.open(str(wavefile),"wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000)
            w.writeframes((timeline/peak*32760).astype("<i2").tobytes())
        change(job,progress=93,message="Dublajlı video hazırlanıyor")
        ff("-i",source,"-i",wavefile,"-map","0:v:0","-map","1:a:0","-c:v","libx264","-preset","fast",
           "-crf","23","-pix_fmt","yuv420p","-c:a","aac","-b:a","128k","-movflags","+faststart",
           "-metadata","comment=Batvia Dub AI-generated voice","-shortest",folder/"result.mp4",timeout=600)
        alive(job)
        change(job,state="done",progress=100,message="Hazır")
    except InterruptedError:
        change(job,state="cancelled",message="İptal edildi")
    except Exception as exc:
        LOG.warning("Dubbing failed (%s)",type(exc).__name__)
        change(job,state="failed",message=str(exc) if isinstance(exc,ValueError) else "Sunucu işlemi tamamlayamadı")
    finally:
        for path in folder.iterdir():
            if path.name!="result.mp4" or job["state"]!="done":
                if path.is_file(): path.unlink(missing_ok=True)

async def maintenance():
    while True:
        clean()
        expired=[]
        with LOCK:
            expired=[c for c in CALLS.values() if c["state"]!="ended" and time.time()-c["created"]>300]
        for c in expired:
            await asyncio.to_thread(end_remote,c)
        await asyncio.sleep(10)

async def warm():
    global READY,MODEL_ERROR
    try:
        await asyncio.get_running_loop().run_in_executor(POOL,ensure_models)
        READY=True
    except Exception as exc:
        MODEL_ERROR=True
        LOG.error("Model initialization failed (%s)",type(exc).__name__)

@asynccontextmanager
async def lifespan(app):
    ROOT.mkdir(mode=0o700,parents=True,exist_ok=True)
    if len(TOKEN)<32: raise RuntimeError("Set BATVIA_API_TOKEN (at least 32 characters)")
    # This service must have a dedicated volume; previous incomplete jobs cannot resume.
    for folder in ROOT.iterdir():
        if folder.is_dir() and re.fullmatch(r"[a-f0-9]{32}",folder.name):
            shutil.rmtree(folder,ignore_errors=True)
    tasks=[asyncio.create_task(warm()),asyncio.create_task(maintenance())]
    yield
    for task in tasks: task.cancel()
    for c in list(CALLS.values()):
        if c["state"]!="ended": await asyncio.to_thread(end_remote,c)

app=FastAPI(title="Batvia Dub",version="1.0",lifespan=lifespan,docs_url=None,redoc_url=None,openapi_url=None)

@app.get("/health")
def health():
    return {"ok":True}

@app.get("/v1/status",dependencies=[Depends(authorize)])
def status():
    return {"ready":READY,"model_error":MODEL_ERROR,"calls":telephony_ready() and READY,
            "busy":occupied(),"max_video_seconds":MAX_VIDEO}

@app.post("/v1/dubs",dependencies=[Depends(authorize)])
async def submit(request:Request,source:str,target:str,consent:bool=False):
    pair(source,target)
    if not consent: raise HTTPException(400,"Konuşmacının izni gerekli")
    if not READY: raise HTTPException(503,"Sunucu modelleri hazır değil")
    clean()
    with LOCK:
        if occupied(): raise HTTPException(409,"Sunucu başka bir işlem yapıyor")
        ident=uuid.uuid4().hex; folder=ROOT/ident; folder.mkdir(mode=0o700)
        job=dict(id=ident,dir=folder,state="uploading",progress=0,message="Video yükleniyor",
                 cancel=False,created=time.time(),source=source,target=target)
        JOBS[ident]=job
    try:
        await store_body(request,folder/"source",MAX_BYTES)
        change(job,state="queued",message="Sırada")
        asyncio.get_running_loop().run_in_executor(POOL,render_video,job)
        return snapshot(job)
    except BaseException:
        with LOCK: JOBS.pop(ident,None)
        shutil.rmtree(folder,ignore_errors=True)
        raise

def job_for(ident):
    job=JOBS.get(ident)
    if not job: raise HTTPException(404,"İş bulunamadı veya süresi doldu")
    return job

@app.get("/v1/dubs/{ident}",dependencies=[Depends(authorize)])
def job_status(ident:str):
    with LOCK: return snapshot(job_for(ident))

@app.get("/v1/dubs/{ident}/result",dependencies=[Depends(authorize)])
def result(ident:str):
    job=job_for(ident)
    if job["state"]!="done": raise HTTPException(409,"Sonuç hazır değil")
    return FileResponse(job["dir"]/"result.mp4",media_type="video/mp4",filename="Batvia-Dub.mp4")

@app.delete("/v1/dubs/{ident}",dependencies=[Depends(authorize)])
def cancel(ident:str):
    with LOCK:
        job=job_for(ident); job["cancel"]=True
        if job["state"] in ("done","failed","cancelled"):
            shutil.rmtree(job["dir"],ignore_errors=True); JOBS.pop(ident,None)
    return {"ok":True}

# Telephone relay: explicit opt-in DTMF; recognized reply goes to owner; the
# owner's own recorded turn is cloned in the target language and played by Twilio.
# No intercept of the normal iPhone telephone line.
class Dial(BaseModel):
    number:str
    source:str="tr"
    target:str="en"
    consent:bool=False

def twclient():
    from twilio.rest import Client
    return Client(SID,TW_TOKEN)

def call_for(ident):
    c=CALLS.get(ident)
    if not c: raise HTTPException(404,"Arama bulunamadı")
    return c

def call_snapshot(c):
    return {k:c[k] for k in ("id","state","message","reply","reply_id","busy")}

def end_remote(c):
    with LOCK:
        c["state"]="ended"; c["message"]="Görüşme sona erdi"
    if c.get("sid"):
        try: twclient().calls(c["sid"]).update(status="completed")
        except Exception: LOG.warning("Provider hangup request failed")

@app.post("/v1/calls",dependencies=[Depends(authorize)])
async def dial(data:Dial):
    pair(data.source,data.target)
    if not data.consent: raise HTTPException(400,"Görüşme izni gerekli")
    if not READY or not telephony_ready(): raise HTTPException(503,"Telefon sağlayıcısı bağlı değil")
    if not re.fullmatch(r"\+[1-9]\d{6,14}",data.number) or data.number not in ALLOWED:
        raise HTTPException(403,"Numara arama izin listesinde değil")
    clean()
    with LOCK:
        if occupied(): raise HTTPException(409,"Sunucu meşgul")
        ident=uuid.uuid4().hex; folder=ROOT/ident; folder.mkdir(mode=0o700)
        c=dict(id=ident,dir=folder,state="dialing",message="Aranıyor",reply="",reply_id=0,busy=False,
               source=data.source,target=data.target,created=time.time(),sid="",consented=False,
               turn=0,play_token=secrets.token_urlsafe(32),seen=set())
        CALLS[ident]=c
    try:
        call=await asyncio.to_thread(twclient().calls.create,to=data.number,from_=CALLER,
            url=f"{PUBLIC}/twilio/{ident}/consent",method="POST",timeout=25,time_limit=300,
            status_callback=f"{PUBLIC}/twilio/{ident}/status",status_callback_method="POST",
            status_callback_event=["completed"])
        with LOCK:
            if c["sid"] and c["sid"]!=call.sid: raise RuntimeError("Mismatched call ID")
            c["sid"]=call.sid
        return call_snapshot(c)
    except Exception:
        await asyncio.to_thread(end_remote,c)
        raise HTTPException(502,"Telefon sağlayıcısı aramayı başlatamadı")

@app.get("/v1/calls/{ident}",dependencies=[Depends(authorize)])
def call_status(ident:str):
    with LOCK: return call_snapshot(call_for(ident))

@app.delete("/v1/calls/{ident}",dependencies=[Depends(authorize)])
async def hangup(ident:str):
    await asyncio.to_thread(end_remote,call_for(ident))
    return {"ok":True}

def render_turn(c):
    try:
        audio=c["dir"]/"turn.wav"
        ff("-i",c["dir"]/"turn-input","-vn","-ar","24000","-ac","1",audio)
        if not 1<=duration(audio)<=20: raise ValueError("Konuşma 1–20 saniye olmalı")
        segments=recognize(audio,c["source"])
        if not segments: raise ValueError("Konuşma algılanamadı")
        text=" ".join(x[2] for x in segments)
        ref=c["dir"]/"turn-ref.wav"; reference_from(audio,segments,ref)
        clone(translated(text,c["source"],c["target"]),c["target"],ref,c["dir"]/"turn-output.wav")
        ff("-i",c["dir"]/"turn-output.wav","-ar","8000","-ac","1","-codec:a","libmp3lame",
           c["dir"]/f"play-{c['turn']}.mp3")
        with LOCK:
            if c["state"]!="ended":
                c["state"]="play"; c["message"]="Çeviri karşı tarafa gönderiliyor"
    except Exception:
        with LOCK:
            if c["state"]!="ended": c["state"]="owner"; c["message"]="Ses işlenemedi; tekrar konuş"
    finally:
        for name in ("turn-input","turn.wav","turn-ref.wav","turn-output.wav"):
            (c["dir"]/name).unlink(missing_ok=True)
        with LOCK: c["busy"]=False

@app.post("/v1/calls/{ident}/turn",dependencies=[Depends(authorize)])
async def send_turn(ident:str,request:Request):
    with LOCK:
        c=call_for(ident)
        if c["state"]!="owner" or c["busy"] or not c["consented"]: raise HTTPException(409,"Konuşma sırası sizde değil")
        if c["turn"]>=20: raise HTTPException(409,"Görüşme tur sınırı doldu")
        c["busy"]=True; c["turn"]+=1; c["state"]="processing"; c["message"]="Ses çevriliyor"
    try:
        await store_body(request,c["dir"]/"turn-input",4*1024*1024)
        asyncio.get_running_loop().run_in_executor(POOL,render_turn,c)
        return call_snapshot(c)
    except BaseException:
        with LOCK:
            c["busy"]=False
            if c["state"]!="ended": c["state"]="owner"
        raise

async def webhook(request,ident):
    from twilio.request_validator import RequestValidator
    form=await request.form()
    url=PUBLIC+request.url.path
    if not telephony_ready() or not RequestValidator(TW_TOKEN).validate(url,dict(form),request.headers.get("X-Twilio-Signature","")):
        raise HTTPException(403,"Invalid provider signature")
    c=call_for(ident)
    incoming=str(form.get("CallSid",""))
    if form.get("AccountSid")!=SID or not re.fullmatch(r"CA[a-fA-F0-9]{32}",incoming):
        raise HTTPException(403,"Invalid provider identity")
    with LOCK:
        if c["sid"] and c["sid"]!=incoming: raise HTTPException(403,"Invalid call")
        c["sid"]=incoming
    return c,form

def xml(response):
    return Response(str(response),media_type="application/xml")

def say(response,c,en,tr):
    response.say(tr if c["target"]=="tr" else en,language="tr-TR" if c["target"]=="tr" else "en-US")

def redirect(response,c):
    response.redirect(f"{PUBLIC}/twilio/{c['id']}/step",method="POST")

@app.post("/twilio/{ident}/consent")
async def consent(request:Request,ident:str):
    from twilio.twiml.voice_response import VoiceResponse,Gather
    c,_=await webhook(request,ident); r=VoiceResponse()
    if c["state"]=="ended": r.hangup(); return xml(r)
    g=Gather(input="dtmf",num_digits=1,timeout=10,action=f"{PUBLIC}/twilio/{ident}/accept",method="POST")
    say(g,c,"This call uses AI translation and voice synthesis. Press one to agree to speech processing, or hang up.",
        "Bu görüşmede yapay zekâ çevirisi ve yapay ses kullanılır. Sesinizin işlenmesini kabul etmek için bire basın veya kapatın.")
    r.append(g); r.hangup(); return xml(r)

@app.post("/twilio/{ident}/accept")
async def accept(request:Request,ident:str):
    from twilio.twiml.voice_response import VoiceResponse
    c,form=await webhook(request,ident); r=VoiceResponse()
    if form.get("Digits")!="1" or c["state"]=="ended":
        c["state"]="ended"; r.hangup(); return xml(r)
    with LOCK:
        c["consented"]=True; c["state"]="owner"; c["message"]="Karşı taraf izin verdi; konuşabilirsiniz"
    say(r,c,"Thank you. Please wait for the other speaker's translation.","Teşekkürler. Diğer konuşmacının çevirisini bekleyin.")
    redirect(r,c); return xml(r)

@app.post("/twilio/{ident}/step")
async def step(request:Request,ident:str):
    from twilio.twiml.voice_response import VoiceResponse,Gather
    c,_=await webhook(request,ident); r=VoiceResponse()
    with LOCK:
        state=c["state"]
        if not c["consented"] or state=="ended" or time.time()-c["created"]>300:
            c["state"]="ended"; r.hangup(); return xml(r)
        if state=="play":
            c["state"]="callee"; c["message"]="Karşı taraf konuşuyor"
            r.play(f"{PUBLIC}/twilio/{ident}/audio/{c['turn']}/{c['play_token']}")
            state="callee"
        if state=="callee":
            g=Gather(input="speech",speech_timeout="auto",timeout=7,language="tr-TR" if c["target"]=="tr" else "en-US",
                     action=f"{PUBLIC}/twilio/{ident}/heard",method="POST",action_on_empty_result=True)
            say(g,c,"Your turn. Please speak after this message.","Sıra sizde. Bu mesajdan sonra konuşun.")
            r.append(g)
        else:
            r.pause(length=2)
        redirect(r,c)
    return xml(r)

@app.post("/twilio/{ident}/heard")
async def heard(request:Request,ident:str):
    from twilio.twiml.voice_response import VoiceResponse
    c,form=await webhook(request,ident); r=VoiceResponse()
    text=str(form.get("SpeechResult","")).strip()[:1000]
    with LOCK:
        if c["state"]=="callee":
            if text:
                c["state"]="reply_processing"; c["message"]="Karşı tarafın sözü çevriliyor"; c["busy"]=True
            else:
                c["state"]="owner"; c["message"]="Yanıt duyulmadı; tekrar konuşabilirsiniz"
        else: text=""
    if text:
        def work():
            try:
                reply=translated(text,c["target"],c["source"])
                with LOCK:
                    if c["state"]!="ended":
                        c["reply"]=reply; c["reply_id"]+=1; c["state"]="owner"; c["message"]="Konuşma sırası sizde"
            except Exception:
                with LOCK:
                    if c["state"]!="ended": c["state"]="owner"; c["message"]="Yanıt çevrilemedi"
            finally:
                with LOCK: c["busy"]=False
        asyncio.get_running_loop().run_in_executor(POOL,work)
    redirect(r,c); return xml(r)

@app.get("/twilio/{ident}/audio/{turn}/{token}")
def call_audio(ident:str,turn:int,token:str):
    c=call_for(ident)
    if not c["consented"] or c["state"]=="ended" or not hmac.compare_digest(token,c["play_token"]) or turn!=c["turn"]:
        raise HTTPException(404)
    file=c["dir"]/f"play-{turn}.mp3"
    if not file.is_file(): raise HTTPException(404)
    return FileResponse(file,media_type="audio/mpeg",headers={"Cache-Control":"no-store"})

@app.post("/twilio/{ident}/status")
async def call_end(request:Request,ident:str):
    c,form=await webhook(request,ident)
    with LOCK: c["state"]="ended"; c["message"]="Görüşme sona erdi"
    return Response(status_code=204)
