import {
  Action,
  ActionPanel,
  Clipboard,
  Color,
  Icon,
  List,
  Toast,
  closeMainWindow,
  getPreferenceValues,
  showHUD,
  showToast,
} from "@raycast/api";
import { useEffect, useState } from "react";
import {
  CaptureMode,
  LoopbackHealth,
  TrovePreferences,
  buildCaptureDeepLink,
  buildScopeDeepLink,
  buildSearchDeepLink,
  buildSettingsDeepLink,
  collectUrlViaTrove,
  fetchLoopbackHealth,
  openTroveDeepLink,
  resolveStateDir,
  validateHttpUrl,
} from "./lib/trove";

export default function QuickCaptureCommand() {
  const prefs = getPreferenceValues<TrovePreferences>();
  const stateDir = resolveStateDir(prefs);

  const [searchText, setSearchText] = useState("");
  const [health, setHealth] = useState<LoopbackHealth | null>(null);
  const [isLoading, setIsLoading] = useState(true);

  useEffect(() => {
    let active = true;
    (async () => {
      try {
        const res = await fetchLoopbackHealth(stateDir);
        if (active) setHealth(res);
      } finally {
        if (active) setIsLoading(false);
      }
    })();
    return () => {
      active = false;
    };
  }, [stateDir]);

  async function triggerCapture(mode: CaptureMode, label: string) {
    try {
      await closeMainWindow();
      await openTroveDeepLink(buildCaptureDeepLink(mode));
    } catch (err) {
      await showToast({
        style: Toast.Style.Failure,
        title: `Failed to start ${label}`,
        message: err instanceof Error ? err.message : String(err),
      });
    }
  }

  async function triggerSearch(mode: "text" | "semantic") {
    try {
      await closeMainWindow();
      await openTroveDeepLink(buildSearchDeepLink(searchText, mode));
    } catch (err) {
      await showToast({
        style: Toast.Style.Failure,
        title: "Failed to open Trove search",
        message: err instanceof Error ? err.message : String(err),
      });
    }
  }

  async function quickCollectClipboardUrl() {
    const toast = await showToast({ style: Toast.Style.Animated, title: "Reading clipboard URL…" });
    try {
      const raw = (await Clipboard.readText())?.trim() ?? "";
      const valid = validateHttpUrl(raw);
      if (!valid) {
        toast.style = Toast.Style.Failure;
        toast.title = "Clipboard does not contain an http(s) URL";
        toast.message = "Use 'Collect URL or Text' for plain text or prompts.";
        return;
      }
      const res = await collectUrlViaTrove({ url: valid, prefs });
      toast.style = Toast.Style.Success;
      toast.title = "Collected Clipboard URL";
      toast.message = res.message;
      await closeMainWindow();
      await showHUD(res.message);
    } catch (err) {
      toast.style = Toast.Style.Failure;
      toast.title = "Clipboard Collect Failed";
      toast.message = err instanceof Error ? err.message : String(err);
    }
  }

  const trimmedQuery = searchText.trim();
  const statusSubtitle = health
    ? `${health.libraryName || "No Library Open"} · 127.0.0.1:${health.port}`
    : "Trove Offline (actions will launch Trove)";

  return (
    <List
      isLoading={isLoading}
      searchText={searchText}
      onSearchTextChange={setSearchText}
      searchBarPlaceholder="Type a query to search Trove, or pick a capture action…"
    >
      {trimmedQuery.length > 0 && (
        <List.Section title="Instant Search in Trove">
          <List.Item
            icon={{ source: Icon.MagnifyingGlass, tintColor: Color.Blue }}
            title={`Search "${trimmedQuery}" in Trove`}
            subtitle="Keyword & Filters"
            actions={
              <ActionPanel>
                <Action title="Search in Trove" icon={Icon.MagnifyingGlass} onAction={() => void triggerSearch("text")} />
              </ActionPanel>
            }
          />
          <List.Item
            icon={{ source: Icon.Stars, tintColor: Color.Purple }}
            title={`Semantic Search "${trimmedQuery}" in Trove`}
            subtitle="On-device visual & semantic search"
            actions={
              <ActionPanel>
                <Action title="Semantic Search in Trove" icon={Icon.Stars} onAction={() => void triggerSearch("semantic")} />
              </ActionPanel>
            }
          />
        </List.Section>
      )}

      <List.Section title="Capture & Collect" subtitle={statusSubtitle}>
        <List.Item
          icon={{ source: Icon.Crop, tintColor: Color.Blue }}
          title="Capture Screen Selection"
          subtitle="Interactive region screenshot into active library"
          accessories={[{ tag: "trove://capture" }]}
          actions={
            <ActionPanel>
              <Action
                title="Capture Selection"
                icon={Icon.Crop}
                onAction={() => void triggerCapture("selection", "Selection Capture")}
              />
            </ActionPanel>
          }
        />
        <List.Item
          icon={{ source: Icon.AppWindow, tintColor: Color.Indigo }}
          title="Capture Window"
          subtitle="Click any window to capture into Trove"
          actions={
            <ActionPanel>
              <Action
                title="Capture Window"
                icon={Icon.AppWindow}
                onAction={() => void triggerCapture("window", "Window Capture")}
              />
            </ActionPanel>
          }
        />
        <List.Item
          icon={{ source: Icon.Desktop, tintColor: Color.Teal }}
          title="Capture Full Screen"
          subtitle="Instant full-display screenshot into Trove"
          actions={
            <ActionPanel>
              <Action
                title="Capture Full Screen"
                icon={Icon.Desktop}
                onAction={() => void triggerCapture("screen", "Full Screen Capture")}
              />
            </ActionPanel>
          }
        />
        <List.Item
          icon={{ source: Icon.Clipboard, tintColor: Color.Green }}
          title="Paste Clipboard into Trove"
          subtitle="Import clipboard image, file, SVG, PDF, prompt, or palette"
          actions={
            <ActionPanel>
              <Action
                title="Paste Clipboard"
                icon={Icon.Clipboard}
                onAction={() => void triggerCapture("clipboard", "Clipboard Paste")}
              />
            </ActionPanel>
          }
        />
        <List.Item
          icon={{ source: Icon.Link, tintColor: Color.Orange }}
          title="Quick Collect Clipboard URL"
          subtitle="Collect the http(s) URL currently on your clipboard"
          actions={
            <ActionPanel>
              <Action title="Collect Clipboard URL" icon={Icon.Link} onAction={() => void quickCollectClipboardUrl()} />
            </ActionPanel>
          }
        />
      </List.Section>

      <List.Section title="Jump to Trove">
        <List.Item
          icon={Icon.MagnifyingGlass}
          title="Focus Search Bar in Trove"
          subtitle="Open Trove and jump straight into global search"
          actions={
            <ActionPanel>
              <Action title="Focus Search" icon={Icon.MagnifyingGlass} onAction={() => void triggerSearch("text")} />
            </ActionPanel>
          }
        />
        <List.Item
          icon={Icon.Tray}
          title="Open Inbox"
          subtitle="Review newly collected assets"
          actions={
            <ActionPanel>
              <Action
                title="Open Inbox"
                icon={Icon.Tray}
                onAction={async () => {
                  await closeMainWindow();
                  await openTroveDeepLink(buildScopeDeepLink("inbox"));
                }}
              />
            </ActionPanel>
          }
        />
        <List.Item
          icon={Icon.AppWindowGrid3x3}
          title="Open All Assets"
          subtitle="Jump to the main asset wall"
          actions={
            <ActionPanel>
              <Action
                title="Open All Assets"
                icon={Icon.AppWindowGrid3x3}
                onAction={async () => {
                  await closeMainWindow();
                  await openTroveDeepLink(buildScopeDeepLink("all"));
                }}
              />
            </ActionPanel>
          }
        />
        <List.Item
          icon={Icon.Layers}
          title="Open Moodboards"
          subtitle="Jump to visual moodboards"
          actions={
            <ActionPanel>
              <Action
                title="Open Moodboards"
                icon={Icon.Layers}
                onAction={async () => {
                  await closeMainWindow();
                  await openTroveDeepLink(buildScopeDeepLink("moodboards"));
                }}
              />
            </ActionPanel>
          }
        />
        <List.Item
          icon={Icon.Gear}
          title="Open Trove Settings (CLI & MCP)"
          subtitle="Install trove CLI, configure Spotlight search, and manage AI clients"
          actions={
            <ActionPanel>
              <Action
                title="Open General & CLI Settings"
                icon={Icon.Gear}
                onAction={async () => {
                  await closeMainWindow();
                  await openTroveDeepLink(buildSettingsDeepLink("general"));
                }}
              />
              <Action
                title="Open MCP Settings"
                icon={Icon.Terminal}
                onAction={async () => {
                  await closeMainWindow();
                  await openTroveDeepLink(buildSettingsDeepLink("mcp"));
                }}
              />
            </ActionPanel>
          }
        />
      </List.Section>
    </List>
  );
}
