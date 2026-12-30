package it.battv;
import org.json.*;
import java.net.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.time.Instant;

final class YouTubeEventService {
 static final class Result { final String server,key,link; Result(String s,String k,String l){server=s;key=k;link=l;} }
 static JSONObject obj(Object... values)throws JSONException{JSONObject o=new JSONObject();for(int i=0;i<values.length;i+=2)o.put((String)values[i],values[i+1]);return o;}
 static void validate(JSONObject e)throws Exception{
  String t=e.optString("title").trim(),p=e.optString("privacy"),d=e.optString("scheduled");
  if(t.isEmpty()||t.length()>100||e.optString("description").length()>5000||!java.util.Arrays.asList("public","private","unlisted").contains(p)||!(e.opt("kids") instanceof Boolean))throw new Exception("Dati evento non validi");
  if(!d.isEmpty()&&!Instant.parse(d).isAfter(Instant.now()))throw new Exception("Scegli una data futura");
 }
 static JSONObject api(String path,JSONObject body,String token,String stage)throws Exception{return api(path,body,token,stage,"POST");}
 static JSONObject api(String path,JSONObject body,String token,String stage,String method)throws Exception{
  HttpURLConnection c=(HttpURLConnection)new URL("https://www.googleapis.com/youtube/v3/"+path).openConnection();
  try{c.setInstanceFollowRedirects(false);c.setConnectTimeout(30000);c.setReadTimeout(30000);c.setRequestMethod(method);c.setRequestProperty("Authorization","Bearer "+token);
   if(body!=null){c.setDoOutput(true);c.setRequestProperty("Content-Type","application/json");try(OutputStream out=c.getOutputStream()){out.write(body.toString().getBytes(StandardCharsets.UTF_8));}}
   int code=c.getResponseCode();InputStream input=code>=200&&code<300?c.getInputStream():c.getErrorStream();ByteArrayOutputStream bytes=new ByteArrayOutputStream();if(input!=null)try(InputStream in=input){byte[] b=new byte[4096];int n;while((n=in.read(b))!=-1)bytes.write(b,0,n);}
   JSONObject json;try{json=new JSONObject(bytes.toString("UTF-8"));}catch(Exception e){json=new JSONObject();}
   if(code<200||code>=300){String reason="errore API";try{reason=json.getJSONObject("error").getJSONArray("errors").getJSONObject(0).optString("reason",reason);}catch(Exception ignored){}throw new Exception(stage+": HTTP "+code+" ("+reason+")");}return json;
  }finally{c.disconnect();}
 }
 static String encode(String v)throws Exception{return URLEncoder.encode(v,"UTF-8");}
 static JSONObject channel(String token)throws Exception{
  JSONArray items=api("channels?part=id,snippet&mine=true",null,token,"Canale YouTube","GET").getJSONArray("items");
  if(items.length()!=1)throw new Exception("Seleziona un account associato a un solo canale YouTube");
  JSONObject item=items.getJSONObject(0);
  return obj("id",item.getString("id"),"title",item.getJSONObject("snippet").getString("title"));
 }
 static JSONArray streams(String token)throws Exception{
  JSONArray all=new JSONArray();String page="";
  do{
   JSONObject result=api("liveStreams?part=id,snippet,cdn,contentDetails,status&mine=true&maxResults=50"+(page.isEmpty()?"":"&pageToken="+encode(page)),null,token,"Elenco stream","GET");
   JSONArray items=result.getJSONArray("items");
   for(int i=0;i<items.length();i++){JSONObject item=items.getJSONObject(i);try{destination(item);all.put(item);}catch(Exception ignored){}}
   page=result.optString("nextPageToken");
  }while(!page.isEmpty()&&all.length()<500);
  return all;
 }
 static Result destination(JSONObject stream)throws Exception{
  JSONObject info=stream.getJSONObject("cdn").getJSONObject("ingestionInfo");String server=info.getString("rtmpsIngestionAddress"),key=info.getString("streamName");URI uri=URI.create(server);
  if(!"rtmps".equals(uri.getScheme())||uri.getHost()==null||!uri.getHost().endsWith(".youtube.com")||key.isEmpty())throw new Exception("Destinazione RTMPS non valida");
  return new Result(server,key,"");
 }
 static Result create(JSONObject e,String token)throws Exception{
  validate(e);String title=e.getString("title").trim(),id="";
  try{
   String selected=e.optString("streamId");JSONObject stream;
   if(!selected.isEmpty()){
    JSONArray candidates=streams(token);stream=null;
    for(int i=0;i<candidates.length();i++){JSONObject candidate=candidates.getJSONObject(i);if(selected.equals(candidate.optString("id"))){stream=candidate;break;}}
    if(stream==null)throw new Exception("Stream non disponibile");
    if("active".equals(stream.optJSONObject("status")==null?"":stream.optJSONObject("status").optString("streamStatus")))throw new Exception("Stream già in uso");
   }else stream=api("liveStreams?part=snippet,cdn,contentDetails",obj("snippet",obj("title",title),"cdn",obj("ingestionType","rtmp","resolution","variable","frameRate","variable"),"contentDetails",obj("isReusable",false)),token,"Creazione flusso");
   Result dest=destination(stream);String server=dest.server,key=dest.key;
   Instant date=e.optString("scheduled").isEmpty()?Instant.now().plusSeconds(60):Instant.parse(e.getString("scheduled"));if(date.isBefore(Instant.now().plusSeconds(30)))date=Instant.now().plusSeconds(30);
   JSONObject event=api("liveBroadcasts?part=snippet,status,contentDetails",obj("snippet",obj("title",title,"description",e.optString("description"),"scheduledStartTime",date.toString()),"status",obj("privacyStatus",e.getString("privacy"),"selfDeclaredMadeForKids",e.getBoolean("kids")),"contentDetails",obj("enableAutoStart",true,"enableAutoStop",true)),token,"Creazione evento");id=event.getString("id");
   api("liveBroadcasts/bind?part=id,contentDetails&id="+URLEncoder.encode(id,"UTF-8")+"&streamId="+URLEncoder.encode(stream.getString("id"),"UTF-8"),null,token,"Associazione evento");
   return new Result(server,key,"https://www.youtube.com/watch?v="+id);
  }catch(Exception ex){String msg=ex.getMessage();if(msg==null||!msg.contains("HTTP "))msg="Creazione evento non completata";throw new Exception(msg+(id.isEmpty()?"":" (evento "+id+")")+". Controlla YouTube Studio prima di riprovare.");}
 }
}