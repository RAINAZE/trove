//! Learn only from current, visible assignments. The latest local confirmation
//! adds one vote to the destination while the asset still belongs to it.
use super::{aspect, color_bucket_of_rgb, source, HashMap, ItemRecord, Request};

#[derive(Clone, Copy, Hash, Eq, PartialEq)]
enum Feature<'a> {
    Tag(&'a str),
    Person(&'a str),
    Family(&'a str),
    Source(&'a str),
    Visual(&'static str, &'static str),
    Format(&'a str),
}

impl<'a> Feature<'a> {
    fn describe(self) -> (&'static str, &'a str, &'static str) {
        match self {
            Self::Tag(tag) => ("tag", tag, ""),
            Self::Person(person) => ("person", person, ""),
            Self::Family(prefix) => ("filename", prefix, ""),
            Self::Source(source) => ("source", source, ""),
            Self::Visual(color, shape) => ("visual", color, shape),
            Self::Format(ext) => ("format", ext, ""),
        }
    }

    fn priority(self) -> usize {
        match self {
            Self::Tag(_) | Self::Person(_) => 5,
            Self::Family(_) => 4,
            Self::Source(_) => 3,
            Self::Visual(_, _) => 2,
            Self::Format(_) => 1,
        }
    }
}

// A numbered family such as "summer-lookbook_014" is useful. Default
// camera names, bare counters and an arbitrary first word are not.
fn family(item: &ItemRecord) -> Option<&str> {
    let mut name = item.name_lower().trim();
    if let Some((stem, ext)) = name.rsplit_once('.') {
        if ext == item.ext_lower.as_str() {
            name = stem;
        }
    }
    let prefix = name.trim_end_matches(|c: char| c.is_ascii_digit());
    if name.len() == prefix.len() {
        return None;
    }
    let prefix = prefix.trim_matches([' ', '_', '-', '.']);
    if prefix.chars().filter(|c| c.is_alphabetic()).take(2).count() < 2
        || matches!(
            prefix,
            "img"
                | "dsc"
                | "dscf"
                | "dscn"
                | "pxl"
                | "dji"
                | "image"
                | "photo"
                | "screenshot"
                | "untitled"
                | "屏幕截图"
                | "照片"
                | "未命名"
        )
    {
        return None;
    }
    Some(prefix)
}

fn features<'a>(item: &'a ItemRecord, request: &'a Request) -> impl Iterator<Item = Feature<'a>> {
    let tags = item
        .tags
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(Feature::Tag);
    let people = item
        .people
        .iter()
        .filter(|s| request.people.contains(*s))
        .map(|s| Feature::Person(s));
    let source = source(item);
    let format = item.ext_lower.as_str();
    let shape = aspect(item);
    let visual = item
        .first_palette_color
        .filter(|_| shape != "other")
        .map(|rgb| Feature::Visual(color_bucket_of_rgb(Some(rgb)), shape));
    tags.chain(people).chain(
        [
            family(item).map(Feature::Family),
            (!source.is_empty()).then_some(Feature::Source(source)),
            visual,
            (!format.is_empty()).then_some(Feature::Format(format)),
        ]
        .into_iter()
        .flatten(),
    )
}

#[derive(Default, Copy, Clone)]
struct Votes {
    count: usize,
    confirmed: usize,
}

impl Votes {
    fn score(self) -> usize {
        self.count + self.confirmed
    }
}

#[derive(Default, Copy, Clone)]
struct Destination<'a> {
    folder: Option<&'a str>,
    best: Votes,
    total: Votes,
}

#[derive(Default, Copy, Clone, PartialEq, Eq, Hash)]
pub(super) struct Suggestion<'a> {
    pub folder: Option<&'a str>,
    pub reason: &'static str,
    pub value: &'a str,
    pub shape: &'static str,
    pub count: usize,
    pub matches: usize,
    pub confirmed: usize,
}

#[derive(Default)]
pub(super) struct Observations<'a>(HashMap<(Feature<'a>, &'a str), Votes>);

impl<'a> Observations<'a> {
    pub(super) fn add(&mut self, item: &'a ItemRecord, folder: &'a str, req: &'a Request) {
        let confirmed = req.confirmed.get(&item.id).is_some_and(|id| id == folder);
        for feature in features(item, req) {
            let votes = self.0.entry((feature, folder)).or_default();
            votes.count += 1;
            votes.confirmed += usize::from(confirmed);
        }
    }

    pub(super) fn finish(self) -> Recommendations<'a> {
        let mut winners = HashMap::new();
        for ((feature, folder), votes) in self.0 {
            let winner = winners.entry(feature).or_insert_with(Destination::default);
            winner.total.count += votes.count;
            winner.total.confirmed += votes.confirmed;
            if votes.score() > winner.best.score() {
                winner.folder = Some(folder);
                winner.best = votes;
            } else if votes.score() == winner.best.score() {
                winner.folder = None;
            }
        }
        Recommendations(winners)
    }
}

pub(super) struct Recommendations<'a>(HashMap<Feature<'a>, Destination<'a>>);

impl<'a> Recommendations<'a> {
    pub(super) fn for_item(&self, item: &'a ItemRecord, req: &'a Request) -> Suggestion<'a> {
        let mut best = Suggestion::default();
        let mut rank = (0, 0);
        for feature in features(item, req) {
            let Some(result) = self.0.get(&feature) else {
                continue;
            };
            // A common format or color alone requires repeated examples. A
            // format shared by multiple destinations is too broad to use.
            if matches!(feature, Feature::Format(_) | Feature::Visual(_, _))
                && result.best.count < 2
            {
                continue;
            }
            if matches!(feature, Feature::Format(_)) && result.best.count != result.total.count {
                continue;
            }
            let priority = (feature.priority(), result.best.score());
            if priority < rank {
                continue;
            }
            let folder = result
                .folder
                .filter(|_| result.best.score() * 2 > result.total.score());
            if priority == rank {
                // Different tags or people may independently point to different
                // folders. Never let their iteration order decide the outcome.
                if best.folder != folder {
                    best.folder = None;
                }
                continue;
            }
            rank = priority;
            let (reason, value, shape) = feature.describe();
            best = Suggestion {
                folder,
                reason,
                value,
                shape,
                count: result.best.count,
                matches: result.total.count,
                confirmed: result.best.confirmed,
            };
        }
        if best.folder.is_some() {
            best
        } else {
            Suggestion::default()
        }
    }
}
