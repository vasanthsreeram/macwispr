# Writes an invented history.json and three invented meetings: python3 library_data.py <folder> <number of dictations>
import json,datetime,os,sys,uuid,random
D=sys.argv[1]; random.seed(4); n=int(sys.argv[2])
now=datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
T=["Could you move the review to Thursday afternoon? The new room is upstairs.","Thanks, that works for me.","Let’s keep the first version small: one screen, one button, and no settings. If people ask for more we can add it in the next round, but I would rather ship on Friday than wait for everything to be perfect.","Reply to Sam and say the budget is final.","Note to self: water the plants.\nAnd call the garage."]
out=[]; t=now-datetime.timedelta(minutes=12)
for i in range(n):
    x=T[i%len(T)]; w=len(x.split())
    out.append(dict(duration=round(w/2.6,2),id=str(uuid.UUID(int=random.getrandbits(128))).upper(),text=x,timestamp=t.strftime("%Y-%m-%dT%H:%M:%SZ"),wordCount=w))
    t-=datetime.timedelta(hours=random.choice([1,2,3,5]) if n<100 else 0.3)
json.dump(out,open(D+"/history.json","w"),ensure_ascii=False,separators=(",",":"),sort_keys=True)
def meet(ago,title,status,dur,segs,**k):
    s=now-datetime.timedelta(hours=ago); id=s.astimezone().strftime("%Y-%m-%d_%H%M%S"); d=f"{D}/Meetings/{id}"; os.makedirs(d,exist_ok=True)
    m=dict(id=id,title=title,startedAt=s.strftime("%Y-%m-%dT%H:%M:%SZ"),durationSeconds=dur,status=status,recordMicrophone=True,recordSystemAudio=True,model="Cohere Nano",wordCount=sum(len(x[3].split()) for x in segs),segmentCount=len(segs)); m.update(k)
    json.dump(m,open(d+"/meeting.json","w"),indent=2,sort_keys=True,ensure_ascii=False)
    if segs: json.dump(dict(segments=[dict(start=a,end=b,source=c,text=e) for a,b,c,e in segs]),open(d+"/transcript.json","w"),indent=2)
    return d
S=[(1,6,"microphone","Shall we start with the launch date?"),(7,14,"system","Yes. The store review takes two days, so Friday is the latest we can hand it in."),(15,21,"microphone","Then the text has to be final on Wednesday."),(23,40,"system","I can take that. I will send a draft tonight, and we go through it together tomorrow morning before the call with the printer.")]
d=meet(2,"Launch plan","done",2712,S,warnings=["Microphone dropped out for 6 s at 12:40 (audio device change?). That part is silent."])
d2=meet(26,"Meeting 2026-12-25 16:00","failed",804,[],error="Couldn’t transcribe this meeting. The recording is saved. Choose Transcribe Recording to try again.")
open(d2+"/mic.pcm","wb").write(b"\0"*32000)
meet(50,"Interview with the garden architect about the terrace","done",3805,S*3)
import wave
for p in (d+"/a.wav",):
    w=wave.open(p,"wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(b"\0"*32000*20); w.close()
os.system(f"afconvert -f m4af -d aac -b 32000 '{d}/a.wav' '{d}/audio.m4a' && rm '{d}/a.wav'")
