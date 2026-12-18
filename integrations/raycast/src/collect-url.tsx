import {
  Action,
  ActionPanel,
  Clipboard,
  Form,
  Icon,
  Toast,
  closeMainWindow,
  getPreferenceValues,
  showHUD,
  showToast,
} from "@raycast/api";
import { useEffect, useState } from "react";
import {
  LoopbackHealth,
  TroveFolder,
  TrovePreferences,
  clipTextViaTrove,
  collectUrlViaTrove,
  fetchLoopbackHealth,
  fetchVisibleFolders,
  resolveStateDir,
  validateHttpUrl,
} from "./lib/trove";

type CollectMode = "media_url" | "web_bookmark" | "text_clip";

interface CollectFormValues {
  mode: CollectMode;
  url: string;
  text: string;
  title: string;
  folderId: string;
  tags: string;
  note: string;
}

export default function CollectUrlCommand() {
  const prefs = getPreferenceValues<TrovePreferences>();
  const stateDir = resolveStateDir(prefs);

  const [mode, setMode] = useState<CollectMode>("media_url");
  const [urlValue, setUrlValue] = useState("");
  const [textValue, setTextValue] = useState("");
  const [folders, setFolders] = useState<TroveFolder[]>([]);
  const [health, setHealth] = useState<LoopbackHealth | null>(null);
  const [isLoading, setIsLoading] = useState(true);
  const [isSubmitting, setIsSubmitting] = useState(false);

  useEffect(() => {
    let active = true;
    (async () => {
      try {
        const [clipText, liveHealth, liveFolders] = await Promise.all([
          Clipboard.readText().catch(() => undefined),
          fetchLoopbackHealth(stateDir),
          fetchVisibleFolders(stateDir),
        ]);
        if (!active) return;

        setHealth(liveHealth);
        if (liveFolders) setFolders(liveFolders);

        const trimmed = (clipText ?? "").trim();
        if (trimmed) {
          const validUrl = validateHttpUrl(trimmed);
          if (validUrl) {
            setMode("media_url");
            setUrlValue(validUrl);
          } else {
            setMode("text_clip");
            setTextValue(trimmed.slice(0, 65_536));
          }
        }
      } finally {
        if (active) setIsLoading(false);
      }
    })();
    return () => {
      active = false;
    };
  }, [stateDir]);

  async function handleSubmit(values: CollectFormValues) {
    if (isSubmitting) return;
    setIsSubmitting(true);
    const toast = await showToast({ style: Toast.Style.Animated, title: "Sending to Trove…" });
    const parsedTags = values.tags
      .split(/[,，]/)
      .map((s) => s.trim())
      .filter(Boolean);
    const targetFolder = values.folderId && values.folderId !== "__default__" ? values.folderId : undefined;

    try {
      if (values.mode === "text_clip") {
        const sourceUrl = values.url.trim() ? validateHttpUrl(values.url) ?? undefined : undefined;
        const clip = await clipTextViaTrove({
          prefs,
          text: values.text,
          title: values.title,
          tags: parsedTags,
          folderId: targetFolder,
          sourceUrl,
        });
        toast.style = Toast.Style.Success;
        toast.title = clip.id ? "Saved text clip in Trove" : "Sent to Trove · Save not confirmed";
        toast.message = clip.id;
        await closeMainWindow();
        await showHUD(clip.id ? "Saved in Trove · " + clip.id : "Sent to Trove · Save not confirmed");
      } else {
        const result = await collectUrlViaTrove({
          url: values.url,
          bookmark: values.mode === "web_bookmark",
          title: values.title,
          folderId: targetFolder,
          tags: parsedTags,
          note: values.note,
          prefs,
        });
        toast.style = Toast.Style.Success;
        toast.title = "Collected to Trove";
        toast.message = result.message;
        if (result.mode === "deeplink") {
          await closeMainWindow();
        }
        await showHUD(result.message);
      }
    } catch (err) {
      toast.style = Toast.Style.Failure;
      toast.title = "Collection Failed";
      toast.message = err instanceof Error ? err.message : String(err);
    } finally {
      setIsSubmitting(false);
    }
  }

  const connectionSummary = health
    ? `Connected to Trove (${health.host}:${health.port})${health.libraryName ? ` · Library: ${health.libraryName}` : ""}`
    : "Trove is not running — bookmarks save offline via CLI; media and clips will launch Trove";

  return (
    <Form
      isLoading={isLoading || isSubmitting}
      actions={
        <ActionPanel>
          <Action.SubmitForm title="Collect to Trove" icon={Icon.Download} onSubmit={handleSubmit} />
        </ActionPanel>
      }
    >
      <Form.Description title="Status" text={connectionSummary} />

      <Form.Dropdown
        id="mode"
        title="Collect Mode"
        value={mode}
        onChange={(v) => setMode(v as CollectMode)}
      >
        <Form.Dropdown.Item value="media_url" title="Collect Media URL (http/https)" icon={Icon.Image} />
        <Form.Dropdown.Item value="web_bookmark" title="Save Lightweight Web Bookmark" icon={Icon.Bookmark} />
        <Form.Dropdown.Item value="text_clip" title="Clip Text / AI Prompt / Code Snippet" icon={Icon.TextDocument} />
      </Form.Dropdown>

      {mode !== "text_clip" ? (
        <Form.TextField
          id="url"
          title="URL"
          placeholder="https://example.com/reference.png"
          value={urlValue}
          onChange={setUrlValue}
          info="Accepts http:// or https:// web links."
        />
      ) : (
        <>
          <Form.TextArea
            id="text"
            title="Text / Prompt"
            placeholder="Paste an AI prompt, color palette (#FF5500 #1E1E2E), code snippet, or note…"
            value={textValue}
            onChange={setTextValue}
            info="Saved as a lightweight note in Trove (up to 256 KB)."
          />
          <Form.TextField
            id="url"
            title="Source URL (Optional)"
            placeholder="https://example.com/article"
            value={urlValue}
            onChange={setUrlValue}
          />
        </>
      )}

      <Form.TextField id="title" title="Title (Optional)" placeholder="Auto-derived if left empty" />

      <Form.Dropdown
        id="folderId"
        title="Target Folder"
        defaultValue="__default__"
        info="Private Vault folders are strictly hidden from Raycast."
      >
        <Form.Dropdown.Item value="__default__" title="Active Scope / Inbox (Default)" icon={Icon.Tray} />
        {folders.map((folder) => (
          <Form.Dropdown.Item
            key={folder.id}
            value={folder.id}
            title={folder.path || folder.name}
            icon={Icon.Folder}
          />
        ))}
      </Form.Dropdown>

      <Form.TextField id="tags" title="Tags (Optional)" placeholder="design, inspiration, prompt" />

      {mode !== "text_clip" && (
        <Form.TextArea id="note" title="Annotation (Optional)" placeholder="Optional note or context…" />
      )}
    </Form>
  );
}
