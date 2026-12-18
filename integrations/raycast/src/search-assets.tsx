import {
  Action,
  ActionPanel,
  Clipboard,
  Color,
  Grid,
  Icon,
  List,
  Toast,
  closeMainWindow,
  getPreferenceValues,
  open,
  showHUD,
  showInFinder,
  showToast,
} from "@raycast/api";
import * as fs from "node:fs";
import { useCallback, useEffect, useRef, useState } from "react";
import {
  SearchResultBundle,
  TroveAssetItem,
  TrovePreferences,
  buildCanonicalAssetUri,
  buildMarkdownTransclusion,
  buildSearchDeepLink,
  buildSettingsDeepLink,
  formatAssetSubtitle,
  hasLocalImageThumbnail,
  openTroveDeepLink,
  searchTroveAssets,
  validateHttpUrl,
} from "./lib/trove";

type SearchModeOption = "keyword" | "semantic";

function iconForAsset(item: TroveAssetItem): { source: Icon; tintColor: Color } {
  const ext = item.ext.toLowerCase();
  if (["mp4", "mov", "webm", "mkv", "avi", "m4v"].includes(ext)) {
    return { source: Icon.Video, tintColor: Color.Purple };
  }
  if (["mp3", "wav", "flac", "aac", "m4a", "ogg", "aiff"].includes(ext)) {
    return { source: Icon.Music, tintColor: Color.Orange };
  }
  if (ext === "pdf") {
    return { source: Icon.Document, tintColor: Color.Red };
  }
  if (["glb", "gltf", "usdz", "usd", "obj", "fbx", "stl", "blend", "3mf"].includes(ext)) {
    return { source: Icon.Box, tintColor: Color.Blue };
  }
  if (["ttf", "otf", "woff", "woff2"].includes(ext)) {
    return { source: Icon.Text, tintColor: Color.Green };
  }
  if (["url", "webloc", "bookmark"].includes(ext)) {
    return { source: Icon.Globe, tintColor: Color.Blue };
  }
  if (["md", "txt", "prompt", "json", "yaml", "ts", "swift", "rs", "py"].includes(ext)) {
    return { source: Icon.CodeBlock, tintColor: Color.Yellow };
  }
  return { source: Icon.Image, tintColor: Color.SecondaryText };
}

function AssetActions({
  item,
  libraryId,
  query,
  mode,
  viewMode,
  onToggleViewMode,
  onRefresh,
}: {
  item: TroveAssetItem;
  libraryId?: string;
  query: string;
  mode: SearchModeOption;
  viewMode: "grid" | "list";
  onToggleViewMode: () => void;
  onRefresh: () => void;
}) {
  const canonicalUri = buildCanonicalAssetUri(item, libraryId);
  const markdownTransclusion = buildMarkdownTransclusion(item, libraryId);
  const localFileExists = Boolean(item.path && fs.existsSync(item.path));
  const safeSourceUrl = item.url ? validateHttpUrl(item.url) : null;

  return (
    <ActionPanel>
      <ActionPanel.Section title="Trove">
        <Action
          title="Reveal in Trove"
          icon={Icon.Eye}
          onAction={async () => {
            try {
              await closeMainWindow();
              await openTroveDeepLink(canonicalUri);
            } catch (err) {
              await showToast({
                style: Toast.Style.Failure,
                title: "Failed to open in Trove",
                message: err instanceof Error ? err.message : String(err),
              });
            }
          }}
        />
        {localFileExists && item.path && (
          <Action
            title="Copy Asset File"
            icon={Icon.Clipboard}
            shortcut={{ modifiers: ["cmd"], key: "return" }}
            onAction={async () => {
              await Clipboard.copy({ file: item.path! });
              await showHUD(`Copied ${item.name}`);
            }}
          />
        )}
        {localFileExists && item.path && (
          <Action
            title="Reveal in Finder"
            icon={Icon.Finder}
            shortcut={{ modifiers: ["cmd", "shift"], key: "f" }}
            onAction={async () => {
              await showInFinder(item.path!);
            }}
          />
        )}
      </ActionPanel.Section>

      <ActionPanel.Section title="Copy & Links">
        <Action.CopyToClipboard
          title="Copy Canonical URI"
          content={canonicalUri}
          shortcut={{ modifiers: ["cmd", "shift"], key: "l" }}
        />
        <Action.CopyToClipboard
          title="Copy Markdown Link"
          content={markdownTransclusion}
          shortcut={{ modifiers: ["cmd", "opt", "shift"], key: "l" }}
        />
        {item.path && (
          <Action.CopyToClipboard
            title="Copy File Path"
            content={item.path}
            shortcut={{ modifiers: ["cmd", "shift"], key: "c" }}
          />
        )}
        <Action.CopyToClipboard title="Copy Asset Name" content={item.name} />
        {safeSourceUrl && (
          <Action
            title="Open Source URL"
            icon={Icon.Globe}
            shortcut={{ modifiers: ["cmd", "shift"], key: "u" }}
            onAction={async () => {
              await open(safeSourceUrl);
            }}
          />
        )}
      </ActionPanel.Section>

      <ActionPanel.Section title="Search & View">
        <Action
          title={viewMode === "grid" ? "Switch to List View" : "Switch to Grid View"}
          icon={viewMode === "grid" ? Icon.List : Icon.AppWindowGrid3x3}
          shortcut={{ modifiers: ["cmd", "shift"], key: "v" }}
          onAction={onToggleViewMode}
        />
        <Action
          title="Open Search in Trove"
          icon={Icon.MagnifyingGlass}
          shortcut={{ modifiers: ["cmd", "shift"], key: "o" }}
          onAction={async () => {
            await closeMainWindow();
            await openTroveDeepLink(buildSearchDeepLink(query, mode === "semantic" ? "semantic" : "text"));
          }}
        />
        <Action
          title="Refresh Results"
          icon={Icon.ArrowClockwise}
          shortcut={{ modifiers: ["cmd"], key: "r" }}
          onAction={onRefresh}
        />
      </ActionPanel.Section>
    </ActionPanel>
  );
}

export default function SearchAssetsCommand() {
  const { troveCliPath, libraryPath, stateDir, defaultViewMode } = getPreferenceValues<TrovePreferences>();
  const [viewMode, setViewMode] = useState<"grid" | "list">(defaultViewMode === "list" ? "list" : "grid");
  const isListLayout = viewMode === "list";
  const toggleViewMode = useCallback(() => {
    setViewMode((prev) => (prev === "grid" ? "list" : "grid"));
  }, []);

  const [query, setQuery] = useState("");
  const [mode, setMode] = useState<SearchModeOption>("keyword");
  const [bundle, setBundle] = useState<SearchResultBundle | null>(null);
  const [isLoading, setIsLoading] = useState(true);
  const [errorMessage, setErrorMessage] = useState<string | null>(null);
  const reqSeqRef = useRef(0);

  const runSearch = useCallback(
    async (q: string, searchMode: SearchModeOption) => {
      const seq = ++reqSeqRef.current;
      setIsLoading(true);
      setErrorMessage(null);
      try {
        const res = await searchTroveAssets({
          query: q,
          mode: searchMode,
          limit: 60,
          prefs: { troveCliPath, libraryPath, stateDir, defaultViewMode },
        });
        if (seq !== reqSeqRef.current) return;
        setBundle(res);
      } catch (err) {
        if (seq !== reqSeqRef.current) return;
        const msg = err instanceof Error ? err.message : String(err);
        setErrorMessage(msg);
        setBundle(null);
      } finally {
        if (seq === reqSeqRef.current) setIsLoading(false);
      }
    },
    [troveCliPath, libraryPath, stateDir, defaultViewMode],
  );

  useEffect(() => {
    const timer = setTimeout(() => {
      void runSearch(query, mode);
    }, query.trim() ? 180 : 0);
    return () => clearTimeout(timer);
  }, [query, mode, runSearch]);

  const items = bundle?.items ?? [];
  const sectionTitle = (() => {
    if (errorMessage) return "Search Unavailable";
    if (!bundle) return "Loading Trove Library…";
    const modeLabel =
      bundle.mode === "semantic_ane"
        ? "Semantic Search"
        : bundle.mode === "lexical_fallback"
          ? "Keyword Fallback (Trove Offline)"
          : query.trim()
            ? "Keyword & Filters"
            : "Recent Assets";
    const vaultTag = bundle.vaultProtected ? " · Private Vault Protected" : "";
    return `${modeLabel} (${items.length}/${bundle.total})${vaultTag}`;
  })();

  const emptyActions = (
    <ActionPanel>
      <Action
        title="Open Search in Trove"
        icon={Icon.MagnifyingGlass}
        onAction={async () => {
          await closeMainWindow();
          await openTroveDeepLink(buildSearchDeepLink(query, mode === "semantic" ? "semantic" : "text"));
        }}
      />
      <Action
        title="Open CLI Settings"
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
      <Action
        title={viewMode === "grid" ? "Switch to List View" : "Switch to Grid View"}
        icon={viewMode === "grid" ? Icon.List : Icon.AppWindowGrid3x3}
        shortcut={{ modifiers: ["cmd", "shift"], key: "v" }}
        onAction={toggleViewMode}
      />
      <Action title="Retry Search" icon={Icon.ArrowClockwise} onAction={() => void runSearch(query, mode)} />
    </ActionPanel>
  );

  if (isListLayout) {
    return (
      <List
        isLoading={isLoading}
        searchText={query}
        onSearchTextChange={setQuery}
        searchBarPlaceholder="Search assets (e.g. tag:ui ext:png star>=4)…"
        searchBarAccessory={
          <List.Dropdown
            tooltip="Search Mode"
            value={mode}
            onChange={(val) => setMode(val as SearchModeOption)}
          >
            <List.Dropdown.Item title="Keyword & Filters" value="keyword" icon={Icon.MagnifyingGlass} />
            <List.Dropdown.Item title="Semantic Search" value="semantic" icon={Icon.Stars} />
          </List.Dropdown>
        }
        throttle
      >
        {errorMessage ? (
          <List.EmptyView
            icon={{ source: Icon.ExclamationMark, tintColor: Color.Orange }}
            title="Could Not Query Trove Library"
            description={errorMessage}
            actions={emptyActions}
          />
        ) : items.length === 0 && !isLoading ? (
          <List.EmptyView
            icon={Icon.MagnifyingGlass}
            title="No Matching Assets"
            description={query.trim() ? `No non-vault assets matched "${query}".` : "Open a library in Trove to browse recent assets."}
            actions={emptyActions}
          />
        ) : (
          <List.Section title={sectionTitle}>
            {items.map((item) => {
              const thumb = hasLocalImageThumbnail(item) ? { source: item.path } : iconForAsset(item);
              const accessories: List.Item.Accessory[] = [];
              if (item.tags.length > 0) {
                accessories.push({ tag: item.tags.slice(0, 2).join(", ") });
              }
              if (typeof item.score === "number" && item.score > 0) {
                accessories.push({ text: `${Math.round(item.score * 100)}%` });
              }
              if (item.star && item.star > 0) {
                accessories.push({ text: "★".repeat(Math.min(5, item.star)) });
              }
              return (
                <List.Item
                  key={item.id}
                  icon={thumb}
                  title={item.name}
                  subtitle={formatAssetSubtitle(item)}
                  accessories={accessories}
                  actions={
                    <AssetActions
                      item={item}
                      libraryId={bundle?.libraryId}
                      query={query}
                      mode={mode}
                      viewMode={viewMode}
                      onToggleViewMode={toggleViewMode}
                      onRefresh={() => void runSearch(query, mode)}
                    />
                  }
                />
              );
            })}
          </List.Section>
        )}
      </List>
    );
  }

  return (
    <Grid
      columns={5}
      fit={Grid.Fit.Fill}
      inset={Grid.Inset.Small}
      isLoading={isLoading}
      searchText={query}
      onSearchTextChange={setQuery}
      searchBarPlaceholder="Search visuals (tag:poster, ext:png, star>=4, or switch to Semantic Search)…"
      searchBarAccessory={
        <Grid.Dropdown
          tooltip="Search Mode"
          value={mode}
          onChange={(val) => setMode(val as SearchModeOption)}
        >
          <Grid.Dropdown.Item title="Keyword & Filters" value="keyword" icon={Icon.MagnifyingGlass} />
          <Grid.Dropdown.Item title="Semantic Search" value="semantic" icon={Icon.Stars} />
        </Grid.Dropdown>
      }
      throttle
    >
      {errorMessage ? (
        <Grid.EmptyView
          icon={{ source: Icon.ExclamationMark, tintColor: Color.Orange }}
          title="Could Not Query Trove Library"
          description={errorMessage}
          actions={emptyActions}
        />
      ) : items.length === 0 && !isLoading ? (
        <Grid.EmptyView
          icon={Icon.MagnifyingGlass}
          title="No Matching Assets"
          description={query.trim() ? `No non-vault assets matched "${query}".` : "Open a library in Trove to browse recent assets."}
          actions={emptyActions}
        />
      ) : (
        <Grid.Section title={sectionTitle}>
          {items.map((item) => {
            const content = hasLocalImageThumbnail(item) ? { source: item.path } : iconForAsset(item);
            return (
              <Grid.Item
                key={item.id}
                content={content}
                title={item.name}
                subtitle={formatAssetSubtitle(item)}
                keywords={[item.ext, ...item.tags]}
                actions={
                  <AssetActions
                    item={item}
                    libraryId={bundle?.libraryId}
                    query={query}
                    mode={mode}
                    viewMode={viewMode}
                    onToggleViewMode={toggleViewMode}
                    onRefresh={() => void runSearch(query, mode)}
                  />
                }
              />
            );
          })}
        </Grid.Section>
      )}
    </Grid>
  );
}
