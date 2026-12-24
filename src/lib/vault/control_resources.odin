package vault

import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"
import hb "odin_test:lib/html_bundle"

CONTROL_FIELDS_ARTIFACT := [?]string{"artifact_id","name","description","kind","content_type","mime","ext","size_bytes","stored_bytes","agent_id","agent_instance_id","chain_id","task_id","project_id","link","created_at","updated_at","revision","content","content_error","content_base64","current_version"}
CONTROL_TEXT_ARTIFACT := [?]string{"name","description","content"}
// artifacts.create with entry/files: the Hub packs the html-bundle ZIP and relays
// it as canonical base64 under this key; the device decodes, re-validates and seals
// the exact archive bytes (the sealed token is returned under the same key).
CONTROL_SEAL_ARTIFACT_CREATE := [?]string{"name","description","content","content_base64"}
// Payload bound for a seal_resource artifacts.create job: base64 of the 15 MiB
// archive plus 1 MiB for name/description/JSON framing.
CONTROL_ARTIFACT_BUNDLE_BASE64_MAX :: (hb.HTML_BUNDLE_MAX_ARCHIVE + 2) / 3 * 4
// artifacts.get of an html-bundle: the Hub relays the stored vault token under
// content_base64; the decrypting side opens it and returns the exact archive bytes
// as canonical base64. Only the ZIP local-header magic and size are checked: this
// is a byte-exact download of an already-stored artifact, and the viewer
// validates the archive on render.
control_artifact_bundle_open :: proc(kr:^Vault_Keyring,record:json.Object,token:string)->(string,bool) {
	kind,_:=record["kind"].(json.String)
	if string(kind)!="html-bundle" || !is_armored(token) do return "",false
	plain,result:=open(token,kr,context.temp_allocator)
	defer if plain!="" do crypto.zero_explicit(raw_data(plain),len(plain))
	if result!=.Ok || len(plain)<4 || len(plain)>hb.HTML_BUNDLE_MAX_ARCHIVE || plain[:4]!="PK\x03\x04" do return "",false
	encoded,err:=base64.encode(transmute([]byte)plain,allocator=context.temp_allocator)
	if err!=nil do return "",false
	return encoded,true
}
// Shape check for a relayed bundle download: canonical-length standard base64 of
// at most the 15 MiB archive. Full decoding happens at the MCP client.
control_artifact_base64_shape_ok :: proc(text:string)->bool {
	if len(text)<8 || len(text)%4!=0 || len(text)>CONTROL_ARTIFACT_BUNDLE_BASE64_MAX do return false
	for c,i in transmute([]byte)text {
		if c>='A' && c<='Z' || c>='a' && c<='z' || c>='0' && c<='9' || c=='+' || c=='/' do continue
		if c=='=' && i>=len(text)-2 && (i==len(text)-1 || text[len(text)-1]=='=') do continue
		return false
	}
	return true
}
// artifacts.update: a rename (name, description) or a new version (content,
// change_summary); the transport never sends both.
CONTROL_SEAL_ARTIFACT_UPDATE := [?]string{"name","description","content","change_summary"}
// artifacts.versions rows: only the change summary is sealed.
CONTROL_FIELDS_ARTIFACT_VERSION := [?]string{"artifact_id","version_no","size_bytes","content_type","mime","ext","change_summary","author_kind","author_id","author_instance_id","rollback_of","created_at"}
CONTROL_TEXT_ARTIFACT_VERSION := [?]string{"change_summary"}
// artifacts.comments.list rows: the anchor's quote fields are sealed top-level
// text; anchor holds only plaintext structure; comments nest below.
CONTROL_FIELDS_ARTIFACT_THREAD := [?]string{"thread_id","artifact_id","artifact_version","status","anchor_kind","anchor","text_quote","prefix","suffix","resolved_in_version","resolved_by","resolved_at","created_by_kind","created_by_id","created_by_instance_id","created_at","updated_at","comment_count","comments"}
CONTROL_TEXT_ARTIFACT_THREAD := [?]string{"text_quote","prefix","suffix"}
CONTROL_FIELDS_ARTIFACT_COMMENT := [?]string{"comment_id","artifact_version","body","author_kind","author_id","author_instance_id","mentions","created_at","updated_at"}
CONTROL_TEXT_ARTIFACT_COMMENT := [?]string{"body"}
// artifacts.comments.create seals the body and the anchor's quote fields.
CONTROL_SEAL_ARTIFACT_COMMENT := [?]string{"body","text_quote","prefix","suffix"}
// Plaintext byte caps of the artifact version/comment fields (content service).
CONTROL_ARTIFACT_CHANGE_SUMMARY_MAX :: 16*1024
CONTROL_ARTIFACT_COMMENT_BODY_MAX :: 64*1024
CONTROL_ARTIFACT_QUOTE_MAX :: 8*1024

control_artifact_type_ok :: proc(fields:json.Object)->bool {
	value,_:=fields["mime"].(json.String);if value=="" do value,_=fields["content_type"].(json.String)
	text:=string(value);if i:=strings.index(text,";");i>=0 do text=text[:i]
	text=strings.to_lower(strings.trim_space(text),context.temp_allocator)
	return text=="text/plain" || text=="text/markdown" || text=="application/json"
}

CONTROL_FIELDS_MEMORY := [?]string{"memory_id","read_only","title","description","body","evidence","title_error","description_error","body_error","evidence_error","type","status","expires_at","agent_ids","project_ids","bridge_ids","template_ids","proposed_by_instance_id","proposed_in_chain_id","created_at","updated_at","revision"}
CONTROL_TEXT_MEMORY := [?]string{"title","description","body","evidence"}
CONTROL_FIELDS_PROJECT := [?]string{"project_id","name","name_error","slug","description","description_error","repo_url","vcs_kind","default_path","state","created_at","updated_at","revision","bridge_paths"}
CONTROL_TEXT_PROJECT := [?]string{"name","description","slug"}
CONTROL_SEAL_PROJECT := [?]string{"name","description"}
CONTROL_FIELDS_ISSUE := [?]string{"issue_id","title","title_error","description","description_error","description_limit","created_by","status","scope_type","target_id","chain_id","vote_count","comment_count","created_at","updated_at","closed_at","revision","comments","comments_next_cursor"}
CONTROL_TEXT_ISSUE := [?]string{"title","description"}
CONTROL_FIELDS_ISSUE_COMMENT := [?]string{"comment_id","issue_id","author_id","author_name","body","body_error","created_at","updated_at"}
CONTROL_TEXT_ISSUE_COMMENT := [?]string{"author_name","body"}
CONTROL_SEAL_ISSUE_COMMENT := [?]string{"body"}
// apps.list/apps.get relay only the app's id and its possibly sealed name and
// description; the Hub merges the opened text into the rest of the reply.
CONTROL_FIELDS_APP := [?]string{"app_id","name","name_error","description","description_error"}
CONTROL_TEXT_APP := [?]string{"name","description"}
// apps.create/apps.update seal only these; manifest path, rule and ids stay plain.
CONTROL_SEAL_APP := [?]string{"name","description"}
// skills.list/skills.get relay only a skill's slug and its sealed title,
// description and (skills.get) body; the Hub merges the opened text back.
CONTROL_FIELDS_SKILL := [?]string{"slug","title","title_error","description","description_error","body","body_error"}
CONTROL_TEXT_SKILL := [?]string{"title","description","body"}
// instances.attach_external/update_external seal the label and the provider
// conversation link; kind, ids and revision stay plain.
CONTROL_SEAL_EXTERNAL := [?]string{"label","conversation_url"}
// work.start seals the record's title and goal and the external agent's label
// and link; work.finish seals its one report. Ids and outcome stay plain.
CONTROL_SEAL_WORK_START := [?]string{"title","goal","label","conversation_url"}
CONTROL_SEAL_WORK_FINISH := [?]string{"summary"}

control_resource_limits :: proc(tool:string)->(kind:string,keys:[]string) {
	switch tool {
	case "artifacts.create":return "artifact",CONTROL_SEAL_ARTIFACT_CREATE[:]
	case "artifacts.update":return "artifact",CONTROL_SEAL_ARTIFACT_UPDATE[:]
	case "artifacts.comments.create":return "artifact_comment",CONTROL_SEAL_ARTIFACT_COMMENT[:]
	case "memories.create","memories.update":return "memory",CONTROL_TEXT_MEMORY[:]
	case "projects.create","projects.update":return "project",CONTROL_SEAL_PROJECT[:]
	case "issues.create","issues.update":return "issue",CONTROL_TEXT_ISSUE[:]
	case "issues.comment":return "issue_comment",CONTROL_SEAL_ISSUE_COMMENT[:]
	case "apps.create","apps.update":return "app",CONTROL_SEAL_APP[:]
	case "instances.attach_external","instances.update_external":return "external",CONTROL_SEAL_EXTERNAL[:]
	case "work.start":return "work",CONTROL_SEAL_WORK_START[:]
	case "work.finish":return "work",CONTROL_SEAL_WORK_FINISH[:]
	}
	return "",nil
}
control_seal_resource_fields :: proc(kr:^Vault_Keyring,tool:string,fields:json.Object)->(string,bool) {
	kind,keys:=control_resource_limits(tool)
	if kind=="" || kr==nil || !keyring_validate(kr) do return "",false
	out:=make(json.Object,context.temp_allocator)
	if _,bundle:=fields["content_base64"];bundle {
		if _,both:=fields["content"];both || tool!="artifacts.create" do return "",false
	}
	for key,value in fields {
		if key=="content_base64" {
			// Untrusted input: re-validate the archive before sealing its exact bytes.
			text,typed:=value.(json.String);if !typed || len(text)>CONTROL_ARTIFACT_BUNDLE_BASE64_MAX do return "",false
			archive,decoded:=hb.html_bundle_decode_base64(string(text),context.temp_allocator);if !decoded do return "",false
			defer if len(archive)>0 do crypto.zero_explicit(raw_data(archive),len(archive))
			if len(archive)==0 || len(archive)>hb.HTML_BUNDLE_MAX_ARCHIVE do return "",false
			checked,bundle_err:=hb.html_bundle_from_zip(archive,"",context.temp_allocator)
			if bundle_err!="" || string(checked.zip)!=string(archive) do return "",false
			token,ok:=seal_string(string(archive),kr,context.temp_allocator);if !ok do return "",false
			out[key]=json.String(token);continue
		}
		known:=false;for allowed in keys do if key==allowed do known=true
		text,typed:=value.(json.String);if !known || !typed do return "",false
		cap:=20000;if key=="title" || key=="name" do cap=500;if kind=="memory" && key=="body" do cap=65536
		if kind=="artifact" && key=="content" do cap=65536
		if key=="change_summary" do cap=CONTROL_ARTIFACT_CHANGE_SUMMARY_MAX
		if kind=="external" {
			cap=200 if key=="label" else 2048
			if strings.trim_space(string(text))=="" do return "",false
		}
		if kind=="work" {
			if key=="label" do cap=200
			if key=="conversation_url" do cap=2048
			if strings.trim_space(string(text))=="" do return "",false
		}
		if kind=="artifact_comment" do cap=CONTROL_ARTIFACT_COMMENT_BODY_MAX if key=="body" else CONTROL_ARTIFACT_QUOTE_MAX
		if !utf8.valid_string(string(text)) || strings.contains(string(text),"\x00") || len(text)>cap || (key=="name" || key=="title" || key=="body" || key=="text_quote") && strings.trim_space(string(text))=="" do return "",false
		token,ok:=seal_string(string(text),kr,context.temp_allocator);if !ok do return "",false
		out[key]=json.String(token)
	}
	encoded,err:=json.marshal(out,allocator=context.temp_allocator);return string(encoded),err==nil
}
