use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};
use scraper::{Html, Selector};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use tempfile::TempDir;

#[derive(Parser)]
#[command(name = "crate-doc", about = "Fetch and read Rust crate documentation")]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Fetch documentation for a crate
    Fetch {
        /// Crate name
        name: String,
        /// Version on crates.io
        #[arg(long)]
        version: Option<String>,
        /// Git repository URL
        #[arg(long)]
        git: Option<String>,
        /// Git branch or tag
        #[arg(long, default_value = "main")]
        branch: String,
        /// Cargo features to enable (comma-separated)
        #[arg(long)]
        features: Option<String>,
        /// Show verbose output from git and cargo
        #[arg(short = 'v', long)]
        verbose: bool,
    },
    /// Read fetched documentation
    Read {
        /// Reference ID (e.g. rinf-8.10.0)
        ref_id: String,
        /// Item path (e.g. foo::bar)
        path: Option<String>,
    },
    /// List fetched crates
    List,
}

#[derive(Serialize, Deserialize)]
struct Metadata {
    name: String,
    lib_name: String,
    version: Option<String>,
    git: Option<String>,
    branch: Option<String>,
    ref_id: String,
}

fn data_dir() -> Result<PathBuf> {
    let dir = dirs::data_dir().context("Could not determine platform data directory")?;
    let dir = dir.join("crate-doc");
    fs::create_dir_all(&dir)?;
    Ok(dir)
}

fn compute_ref_id(name: &str, version: Option<&str>, git: Option<&str>, branch: &str) -> String {
    if let Some(v) = version {
        format!("{name}-{v}")
    } else if git.is_some() {
        let mut hasher = Sha256::new();
        hasher.update(git.unwrap().as_bytes());
        hasher.update(branch.as_bytes());
        let hash = hasher.finalize();
        format!("{name}-{}", &hex::encode(hash)[..8])
    } else {
        format!("{name}-latest")
    }
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<()> {
    if src.is_dir() {
        fs::create_dir_all(dst)?;
        for entry in fs::read_dir(src)? {
            let entry = entry?;
            copy_dir_recursive(&entry.path(), &dst.join(entry.file_name()))?;
        }
    } else {
        fs::copy(src, dst)?;
    }
    Ok(())
}

fn stable_rustdoc_flags() -> &'static str {
    "--check-cfg=cfg(docsrs)"
}

fn find_lib_name(doc_dir: &Path, crate_name: &str) -> Result<String> {
    let expected = crate_name.replace('-', "_");
    if doc_dir.join(&expected).is_dir() {
        return Ok(expected);
    }
    for entry in fs::read_dir(doc_dir)? {
        let entry = entry?;
        if !entry.file_type()?.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') || name == "src" || name == "implementors" || name == "shared" {
            continue;
        }
        return Ok(name);
    }
    bail!("Could not determine lib name for crate '{crate_name}'")
}

fn fetch_crates_io(
    name: &str,
    version: &str,
    features: Option<&str>,
    temp: &Path,
    verbose: bool,
) -> Result<PathBuf> {
    let cargo_toml = if let Some(f) = features {
        let f_quoted = f
            .split(',')
            .map(|s| format!("\"{}\"", s.trim()))
            .collect::<Vec<_>>()
            .join(", ");
        format!(
            r#"[package]
name = "doc-gen"
version = "0.1.0"
edition = "2021"

[dependencies]
{name} = {{ version = "{version}", features = [{f_quoted}] }}
"#
        )
    } else {
        format!(
            r#"[package]
name = "doc-gen"
version = "0.1.0"
edition = "2021"

[dependencies]
{name} = "{version}"
"#
        )
    };

    fs::write(temp.join("Cargo.toml"), cargo_toml)?;
    fs::create_dir_all(temp.join("src"))?;
    fs::write(temp.join("src/lib.rs"), "")?;

    let mut cmd = Command::new("cargo");
    cmd.args(["doc", "-p", name, "--no-deps"])
        .current_dir(temp)
        .env("RUSTDOCFLAGS", stable_rustdoc_flags());

    if let Some(f) = features {
        cmd.args(["--features", f]);
    }

    if !verbose {
        cmd.stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
    }

    let status = cmd.status().context("Failed to run cargo doc")?;
    if !status.success() {
        bail!("cargo doc failed for {name}@{version}");
    }

    Ok(temp.join("target/doc"))
}

fn fetch_git(
    name: &str,
    git_url: &str,
    branch: &str,
    features: Option<&str>,
    temp: &Path,
    verbose: bool,
) -> Result<PathBuf> {
    let mut git_cmd = Command::new("git");
    git_cmd
        .args([
            "clone",
            "--branch",
            branch,
            "--depth",
            "1",
            git_url,
            &temp.join("repo").to_string_lossy(),
        ])
        .current_dir(temp);

    if !verbose {
        git_cmd
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
    }

    let status = git_cmd.status().context("Failed to run git clone")?;
    if !status.success() {
        bail!("git clone failed for {git_url} branch {branch}");
    }

    let repo_dir = temp.join("repo");

    let mut cmd = Command::new("cargo");
    cmd.args(["doc", "-p", name, "--no-deps"])
        .current_dir(&repo_dir)
        .env("RUSTDOCFLAGS", stable_rustdoc_flags());

    if let Some(f) = features {
        cmd.args(["--features", f]);
    }

    if !verbose {
        cmd.stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
    }

    let status = cmd.status().context("Failed to run cargo doc")?;
    if !status.success() {
        bail!("cargo doc failed for {name} from git");
    }

    Ok(repo_dir.join("target/doc"))
}

fn cmd_fetch(
    name: &str,
    version: Option<&str>,
    git: Option<&str>,
    branch: &str,
    features: Option<&str>,
    verbose: bool,
) -> Result<String> {
    let ref_id = compute_ref_id(name, version, git, branch);
    let data = data_dir()?;
    let crate_dir = data.join(&ref_id);

    if crate_dir.exists() {
        println!("{ref_id}");
        return Ok(ref_id);
    }

    let temp = TempDir::new()?;
    let doc_src = if let Some(git_url) = git {
        fetch_git(name, git_url, branch, features, temp.path(), verbose)?
    } else {
        let ver = version.context("--version is required when not using --git")?;
        fetch_crates_io(name, ver, features, temp.path(), verbose)?
    };

    fs::create_dir_all(&crate_dir)?;
    copy_dir_recursive(&doc_src, &crate_dir.join("doc"))?;

    let lib_name = find_lib_name(&crate_dir.join("doc"), name)?;

    let metadata = Metadata {
        name: name.to_string(),
        lib_name,
        version: version.map(String::from),
        git: git.map(String::from),
        branch: if git.is_some() {
            Some(branch.to_string())
        } else {
            None
        },
        ref_id: ref_id.clone(),
    };

    fs::write(
        crate_dir.join("metadata.json"),
        serde_json::to_string_pretty(&metadata)?,
    )?;

    println!("{ref_id}");
    Ok(ref_id)
}

fn cmd_list() -> Result<()> {
    let data = data_dir()?;
    if !data.exists() {
        return Ok(());
    }
    for entry in fs::read_dir(&data)? {
        let entry = entry?;
        if !entry.file_type()?.is_dir() {
            continue;
        }
        let ref_id = entry.file_name().to_string_lossy().to_string();
        let meta_path = entry.path().join("metadata.json");
        if let Ok(json) = fs::read_to_string(&meta_path) {
            if let Ok(meta) = serde_json::from_str::<Metadata>(&json) {
                if meta.version.is_some() {
                    println!("{}  ({}@{})", ref_id, meta.name, meta.version.unwrap());
                } else if meta.git.is_some() {
                    println!(
                        "{}  ({} git:{} branch:{})",
                        ref_id,
                        meta.name,
                        meta.git.unwrap(),
                        meta.branch.unwrap_or_default()
                    );
                } else {
                    println!("{ref_id}");
                }
                continue;
            }
        }
        println!("{ref_id}");
    }
    Ok(())
}

fn resolve_item_path(doc_dir: &Path, lib_name: &str, path: &str) -> Result<PathBuf> {
    let segments: Vec<&str> = path.split("::").collect();

    let (module_segments, item_name) = if segments.len() == 1 {
        (&[] as &[&str], segments[0])
    } else {
        (
            &segments[..segments.len() - 1],
            segments[segments.len() - 1],
        )
    };

    let mut module_dir = doc_dir.join(lib_name);
    for &seg in module_segments {
        module_dir = module_dir.join(seg);
    }

    if !module_dir.is_dir() {
        bail!("Module path not found: {path}");
    }

    // Try as module: {dir}/{name}/index.html
    let module_path = module_dir.join(item_name).join("index.html");
    if module_path.exists() {
        return Ok(module_path);
    }

    // Try all doc type prefixes with name variants
    let variants = name_variants(item_name);
    let prefixes = [
        "struct", "enum", "trait", "fn", "type", "constant", "macro", "union",
    ];

    for prefix in prefixes {
        for variant in &variants {
            let p = module_dir.join(format!("{prefix}.{variant}.html"));
            if p.exists() {
                return Ok(p);
            }
        }
    }

    let available = list_available_items(&module_dir);
    bail!(
        "Item '{item_name}' not found under {}. Available items:\n{}",
        if module_segments.is_empty() {
            lib_name.to_string()
        } else {
            module_segments.join("::")
        },
        available.join("\n")
    )
}

fn name_variants(name: &str) -> Vec<String> {
    let mut variants = vec![name.to_string()];

    let pascal: String = name
        .split('_')
        .map(|part| {
            let mut c = part.chars();
            match c.next() {
                None => String::new(),
                Some(f) => f.to_uppercase().to_string() + c.as_str(),
            }
        })
        .collect();
    if pascal != name {
        variants.push(pascal);
    }

    let snake: String = name
        .chars()
        .enumerate()
        .flat_map(|(i, c)| {
            if c.is_uppercase() && i > 0 {
                vec!['_', c.to_lowercase().next().unwrap()]
            } else if c.is_uppercase() {
                vec![c.to_lowercase().next().unwrap()]
            } else {
                vec![c]
            }
        })
        .collect();
    if snake != name {
        variants.push(snake);
    }

    variants
}

fn list_available_items(dir: &Path) -> Vec<String> {
    let mut items = Vec::new();
    let Ok(entries) = fs::read_dir(dir) else {
        return items;
    };

    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name == "index.html" || name.starts_with('.') {
            continue;
        }
        let path = entry.path();
        if path.is_dir() {
            items.push(format!("{name}/ (module)"));
        } else if name.ends_with(".html") {
            let stem = name.trim_end_matches(".html");
            if let Some((prefix, item_name)) = stem.split_once('.') {
                items.push(format!("{item_name} ({prefix})"));
            }
        }
    }
    items.sort();
    items
}

/// Parsed representation of a rustdoc HTML page.
enum DocPage {
    Item(ItemDoc),
    Module(ModuleDoc),
    AllItems(AllItemsDoc),
}

/// Documentation for a single item (struct, enum, fn, trait, etc.).
struct ItemDoc {
    name: String,
    kind: String,
    signature: Option<String>,
    description: Option<String>,
    sections: Vec<ItemSection>,
    trait_impls: Vec<TraitImplDoc>,
}

/// Documentation for a module or crate root page.
struct ModuleDoc {
    name: String,
    description: Option<String>,
    sections: Vec<DocSection>,
    item_groups: Vec<ItemGroup>,
}

/// The "List of all items" page.
struct AllItemsDoc {
    item_groups: Vec<ItemGroup>,
}

struct ItemSection {
    title: String,
    content: String,
}

struct DocSection {
    title: Option<String>,
    content: String,
}

struct ItemGroup {
    kind: String,
    items: Vec<ItemEntry>,
}

struct ItemEntry {
    name: String,
    description: String,
}

struct TraitImplDoc {
    trait_name: String,
    methods: Vec<MethodDoc>,
}

struct MethodDoc {
    signature: String,
    description: String,
}

impl fmt::Display for DocPage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DocPage::Item(doc) => fmt::Display::fmt(doc, f),
            DocPage::Module(doc) => fmt::Display::fmt(doc, f),
            DocPage::AllItems(doc) => fmt::Display::fmt(doc, f),
        }
    }
}

impl fmt::Display for ModuleDoc {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // Heading
        writeln!(f, "{}", self.name)?;
        writeln!(f)?;

        // Description
        if let Some(desc) = &self.description {
            if !desc.is_empty() {
                writeln!(f, "{}", desc)?;
                writeln!(f)?;
            }
        }

        // Sections
        for section in &self.sections {
            if let Some(title) = &section.title {
                writeln!(f, "{}", title)?;
            }
            if !section.content.is_empty() {
                writeln!(f, "{}", section.content)?;
            }
            writeln!(f)?;
        }

        // Item groups
        if !self.item_groups.is_empty() {
            writeln!(f, "Item Groups")?;
            writeln!(f)?;
            for group in &self.item_groups {
                write_item_group(f, group)?;
            }
        }

        Ok(())
    }
}

impl fmt::Display for ItemDoc {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(f, "{}: {}", self.kind, self.name)?;
        writeln!(f)?;

        // Description
        if let Some(desc) = &self.description {
            if !desc.is_empty() {
                writeln!(f, "{}", desc)?;
                writeln!(f)?;
            }
        }

        // Signature
        if let Some(sig) = &self.signature {
            writeln!(f, "Signature:")?;
            writeln!(f, "  {}", sig)?;
            writeln!(f)?;
        }

        // Sections
        for section in &self.sections {
            writeln!(f, "{}", section.title)?;
            if !section.content.is_empty() {
                writeln!(f, "{}", section.content)?;
            }
            writeln!(f)?;
        }

        // Trait implementations
        if !self.trait_impls.is_empty() {
            writeln!(f, "Trait Implementations")?;
            writeln!(f)?;
            for impl_doc in &self.trait_impls {
                write_trait_impl(f, impl_doc)?;
            }
        }

        Ok(())
    }
}

impl fmt::Display for AllItemsDoc {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(f, "All Items")?;
        writeln!(f)?;
        for group in &self.item_groups {
            write_item_group(f, group)?;
        }
        Ok(())
    }
}

fn write_item_group(f: &mut fmt::Formatter<'_>, group: &ItemGroup) -> fmt::Result {
    writeln!(f, "  {}", group.kind)?;
    for item in &group.items {
        write!(f, "    {}", item.name)?;
        if !item.description.is_empty() {
            let pad = if item.name.len() < 48 {
                48 - item.name.len()
            } else {
                2
            };
            write!(f, "{:width$}{}", "", item.description, width = pad)?;
        }
        writeln!(f)?;
    }
    writeln!(f)?;
    Ok(())
}

fn write_trait_impl(f: &mut fmt::Formatter<'_>, impl_doc: &TraitImplDoc) -> fmt::Result {
    writeln!(f, "  {}", impl_doc.trait_name)?;
    for method in &impl_doc.methods {
        writeln!(f, "    · {}", method.signature)?;
        if !method.description.is_empty() {
            writeln!(f, "      {}", method.description)?;
        }
    }
    writeln!(f)?;
    Ok(())
}

fn cmd_read(ref_id: &str, path: Option<&str>) -> Result<()> {
    let data = data_dir()?;
    let crate_dir = data.join(ref_id);

    if !crate_dir.exists() {
        bail!("Reference '{ref_id}' not found. Fetch it first with 'crate-doc fetch'");
    }

    let meta_json =
        fs::read_to_string(crate_dir.join("metadata.json")).context("metadata.json not found")?;
    let meta: Metadata = serde_json::from_str(&meta_json)?;

    let doc_dir = crate_dir.join("doc");

    let html_path = if let Some(p) = path {
        resolve_item_path(&doc_dir, &meta.lib_name, p)?
    } else {
        doc_dir.join(&meta.lib_name).join("index.html")
    };

    if !html_path.exists() {
        bail!("Documentation file not found: {}", html_path.display());
    }

    let html_content = fs::read_to_string(&html_path)?;
    let doc = parse_doc_page(&html_content);
    println!("{doc}");
    Ok(())
}

/// Selectors used throughout the parser, created once.
struct Selectors {
    main_content: Selector,
    main_heading: Selector,
    item_decl: Selector,
    top_doc: Selector,
    docblock: Selector,
    section_header: Selector,
    item_table_a: Selector,
    implementors_toggle: Selector,
    impl_section: Selector,
    impl_code_header: Selector,
    method_toggle: Selector,
    method_section: Selector,
    method_code_header: Selector,
    all_items_h3: Selector,
    all_items_li_a: Selector,
}

impl Selectors {
    fn new() -> Self {
        Self {
            main_content: Selector::parse("#main-content").unwrap(),
            main_heading: Selector::parse(".main-heading").unwrap(),
            item_decl: Selector::parse("pre.item-decl").unwrap(),
            top_doc: Selector::parse("details.top-doc").unwrap(),
            docblock: Selector::parse(".docblock").unwrap(),
            section_header: Selector::parse("h2.section-header").unwrap(),
            item_table_a: Selector::parse("dt > a").unwrap(),
            implementors_toggle: Selector::parse("details.implementors-toggle").unwrap(),
            impl_section: Selector::parse("section.impl").unwrap(),
            impl_code_header: Selector::parse("h3.code-header").unwrap(),
            method_toggle: Selector::parse("details.method-toggle").unwrap(),
            method_section: Selector::parse("section.method").unwrap(),
            method_code_header: Selector::parse("h4.code-header").unwrap(),
            all_items_h3: Selector::parse("h3").unwrap(),
            all_items_li_a: Selector::parse("ul.all-items > li > a").unwrap(),
        }
    }
}

/// What kind of rustdoc page are we looking at?
fn detect_page_kind(document: &Html) -> &'static str {
    // Check body CSS classes to determine page type
    if let Some(body) = document.select(&Selector::parse("body").unwrap()).next() {
        let class = body.value().attr("class").unwrap_or("");
        if class.contains("mod") {
            return if class.contains("crate") {
                "crate"
            } else {
                "module"
            };
        }
        if class.contains("struct")
            || class.contains("enum")
            || class.contains("trait")
            || class.contains("fn")
            || class.contains("type")
            || class.contains("constant")
            || class.contains("macro")
            || class.contains("union")
        {
            return "item";
        }
        if class.contains("sys") {
            return "all_items";
        }
    }
    "unknown"
}

fn parse_doc_page(html: &str) -> DocPage {
    let document = Html::parse_document(html);
    let s = Selectors::new();

    let main_el = match document.select(&s.main_content).next() {
        Some(el) => el,
        None => {
            return DocPage::Module(ModuleDoc {
                name: String::new(),
                description: None,
                sections: vec![],
                item_groups: vec![],
            });
        }
    };

    match detect_page_kind(&document) {
        "crate" | "module" => parse_module_page(main_el, &s),
        "item" => parse_item_page(main_el, &s),
        "all_items" => parse_all_items_page(main_el, &s),
        _ => DocPage::Module(ModuleDoc {
            name: String::new(),
            description: None,
            sections: vec![],
            item_groups: vec![],
        }),
    }
}

fn parse_item_page(main_el: scraper::ElementRef, s: &Selectors) -> DocPage {
    let heading = main_el.select(&s.main_heading).next();

    let (name, kind) = heading
        .and_then(|h| h.select(&Selector::parse("h1").unwrap()).next())
        .map(|h1| {
            let mut kind = String::new();
            let mut name = String::new();
            for child in h1.children() {
                if let Some(el) = scraper::ElementRef::wrap(child) {
                    let tag = el.value().name();
                    if tag == "span" {
                        name = el.text().collect::<Vec<_>>().join("");
                    } else if tag == "button" {
                        // skip "Copy item path" button
                    }
                } else if let Some(t) = child.value().as_text() {
                    kind.push_str(t);
                }
            }
            (strip_heading_text(&name), strip_heading_text(&kind))
        })
        .unwrap_or_default();

    let signature = main_el
        .select(&s.item_decl)
        .next()
        .map(|el| el.text().collect::<Vec<_>>().join(""));

    let description = main_el
        .select(&s.top_doc)
        .next()
        .and_then(|details| details.select(&s.docblock).next())
        .map(|db| db.text().collect::<Vec<_>>().join(""))
        .map(|d| collapse_whitespace(&d));

    // Parse sections: each h2.section-header introduces a section
    let mut sections = Vec::new();
    let mut trait_impls = Vec::new();

    for h2 in main_el.select(&s.section_header) {
        let title = strip_heading_text(&h2.text().collect::<Vec<_>>().join(""));

        // Gather content between this h2 and the next h2
        let content = collect_text_until_next_section(h2, &|el| {
            el.value().name() == "h2" && el.value().attr("class") == Some("section-header")
        });

        // Check if this section contains implementors
        let impls = parse_trait_impls(h2, s);
        if !impls.is_empty() {
            trait_impls.extend(impls);
        } else if !content.is_empty() {
            sections.push(ItemSection { title, content });
        }
    }

    DocPage::Item(ItemDoc {
        name,
        kind,
        signature,
        description,
        sections,
        trait_impls,
    })
}

fn parse_trait_impls(after_element: scraper::ElementRef, s: &Selectors) -> Vec<TraitImplDoc> {
    let mut impls = Vec::new();

    // Walk following siblings looking for implementors-toggle
    let mut current = after_element.next_sibling();
    while let Some(node) = current {
        if let Some(el) = scraper::ElementRef::wrap(node) {
            if el.value().name() == "h2" && el.value().attr("class") == Some("section-header") {
                break;
            }
            if el.value().name() == "details"
                || el.value().id()
                    == Some(&format!(
                        "{}-list",
                        after_element.value().id().unwrap_or("")
                    ))
            {
                // Check inside this container for implementors-toggle
                for details in el.select(&s.implementors_toggle) {
                    if let Some(trait_impl) = parse_single_trait_impl(details, s) {
                        impls.push(trait_impl);
                    }
                }
                // Also check direct child implementors within div containers
                for child in el.children() {
                    if let Some(child_el) = scraper::ElementRef::wrap(child) {
                        for details in child_el.select(&s.implementors_toggle) {
                            if let Some(trait_impl) = parse_single_trait_impl(details, s) {
                                impls.push(trait_impl);
                            }
                        }
                    }
                }
            }
        }
        current = node.next_sibling();
    }

    impls
}

fn parse_single_trait_impl(details: scraper::ElementRef, s: &Selectors) -> Option<TraitImplDoc> {
    let impl_section = details.select(&s.impl_section).next()?;

    let header = impl_section.select(&s.impl_code_header).next()?;
    let trait_name = header
        .select(&Selector::parse("a.trait").unwrap())
        .next()
        .map(|a| a.text().collect::<Vec<_>>().join(""))
        .unwrap_or_else(|| header.text().collect::<Vec<_>>().join(""));

    let mut methods = Vec::new();
    for method_details in details.select(&s.method_toggle) {
        if let Some(method_section) = method_details.select(&s.method_section).next() {
            let sig = method_section
                .select(&s.method_code_header)
                .next()
                .map(|h4| h4.text().collect::<Vec<_>>().join(""))
                .unwrap_or_default();
            let desc = method_details
                .select(&s.docblock)
                .next()
                .map(|db| collapse_whitespace(&db.text().collect::<Vec<_>>().join("")))
                .unwrap_or_default();
            methods.push(MethodDoc {
                signature: sig.trim().to_string(),
                description: desc,
            });
        }
    }

    Some(TraitImplDoc {
        trait_name: trait_name.trim().to_string(),
        methods,
    })
}

fn parse_module_page(main_el: scraper::ElementRef, s: &Selectors) -> DocPage {
    let name = main_el
        .select(&s.main_heading)
        .next()
        .and_then(|h| h.select(&Selector::parse("h1").unwrap()).next())
        .map(|h1| {
            let mut parts = Vec::new();
            for child in h1.children() {
                if let Some(el) = scraper::ElementRef::wrap(child) {
                    let tag = el.value().name();
                    // Skip "Copy item path" button
                    if tag == "button" {
                        continue;
                    }
                    // Skip out-of-band span (version, copy-path button)
                    if let Some(class) = el.value().attr("class") {
                        if class == "out-of-band" {
                            continue;
                        }
                    }
                    parts.push(el.text().collect::<Vec<_>>().join(""));
                } else if let Some(t) = child.value().as_text() {
                    parts.push(t.to_string());
                }
            }
            strip_heading_text(&parts.join(""))
        })
        .unwrap_or_default();

    // Top-level description from .top-doc > .docblock
    let raw_description = main_el
        .select(&s.top_doc)
        .next()
        .and_then(|details| details.select(&s.docblock).next());

    let (description, sections) = if let Some(docblock) = raw_description {
        parse_docblock_with_sections(docblock)
    } else {
        (None, vec![])
    };

    // Parse item groups (structs, enums, traits, etc.)
    let item_groups = parse_item_groups(main_el, s);

    DocPage::Module(ModuleDoc {
        name,
        description,
        sections,
        item_groups,
    })
}

/// Split a `.docblock` into a lead description and a list of headed sections.
fn parse_docblock_with_sections(
    docblock: scraper::ElementRef,
) -> (Option<String>, Vec<DocSection>) {
    let mut sections = Vec::new();
    let mut description_parts = Vec::new();

    for child in docblock.children() {
        if let Some(el) = scraper::ElementRef::wrap(child) {
            let tag = el.value().name();
            if tag == "h2" || tag == "h3" {
                let title = strip_heading_text(&el.text().collect::<Vec<_>>().join(""));
                let content =
                    collapse_whitespace(&collect_text_from_element(el).unwrap_or_default());
                sections.push(DocSection {
                    title: Some(title),
                    content,
                });
            } else {
                // Accumulate lead description
                let text: String = el.text().collect();
                if !text.trim().is_empty() {
                    description_parts.push(text);
                }
            }
        } else if let Some(t) = child.value().as_text() {
            if !t.trim().is_empty() {
                description_parts.push(t.to_string());
            }
        }
    }

    let description = if description_parts.is_empty() {
        None
    } else {
        Some(collapse_whitespace(&description_parts.join(" ")))
    };

    (description, sections)
}

fn parse_item_groups(main_el: scraper::ElementRef, s: &Selectors) -> Vec<ItemGroup> {
    let mut groups = Vec::new();

    for h2 in main_el.select(&s.section_header) {
        let kind = h2
            .text()
            .collect::<Vec<_>>()
            .join("")
            .trim_end_matches('§')
            .trim()
            .to_string();

        // Find the next <dl class="item-table"> after this h2
        let mut current = h2.next_sibling();
        while let Some(node) = current {
            if let Some(el) = scraper::ElementRef::wrap(node) {
                if el.value().name() == "h2" && el.value().attr("class") == Some("section-header") {
                    break;
                }
                if el.value().name() == "dl"
                    && el
                        .value()
                        .attr("class")
                        .map_or(false, |c| c.contains("item-table"))
                {
                    let items = parse_item_table(el, s);
                    if !items.is_empty() {
                        groups.push(ItemGroup { kind, items });
                    }
                    break;
                }
            }
            current = node.next_sibling();
        }
    }

    groups
}

fn parse_item_table(dl: scraper::ElementRef, s: &Selectors) -> Vec<ItemEntry> {
    let mut items = Vec::new();
    let mut current_name: Option<String> = None;

    for child in dl.children() {
        if let Some(el) = scraper::ElementRef::wrap(child) {
            let tag = el.value().name();
            if tag == "dt" {
                current_name = el
                    .select(&s.item_table_a)
                    .next()
                    .map(|a| a.text().collect::<Vec<_>>().join(""));
            } else if tag == "dd" {
                let desc = el.text().collect::<Vec<_>>().join("").trim().to_string();
                if let Some(name) = current_name.take() {
                    items.push(ItemEntry {
                        name,
                        description: desc,
                    });
                }
            }
        }
    }

    items
}

fn parse_all_items_page(main_el: scraper::ElementRef, s: &Selectors) -> DocPage {
    let mut groups = Vec::new();

    for h3 in main_el.select(&s.all_items_h3) {
        let kind = h3.text().collect::<Vec<_>>().join("").trim().to_string();

        // Find the next <ul class="all-items"> after this h3
        let mut current = h3.next_sibling();
        while let Some(node) = current {
            if let Some(el) = scraper::ElementRef::wrap(node) {
                if el.value().name() == "h3" {
                    break;
                }
                if el.value().name() == "ul" && el.value().attr("class") == Some("all-items") {
                    let mut items = Vec::new();
                    for li_a in el.select(&s.all_items_li_a) {
                        let name = li_a.text().collect::<Vec<_>>().join("");
                        items.push(ItemEntry {
                            name,
                            description: String::new(),
                        });
                    }
                    if !items.is_empty() {
                        groups.push(ItemGroup { kind, items });
                    }
                    break;
                }
            }
            current = node.next_sibling();
        }
    }

    DocPage::AllItems(AllItemsDoc {
        item_groups: groups,
    })
}

/// Collect text from `start_element`'s subsequent siblings until an element
/// matching `stop_predicate` is found. Stops at the next h2.section-header by
/// default.
fn collect_text_until_next_section<P>(
    start_element: scraper::ElementRef,
    stop_predicate: &P,
) -> String
where
    P: Fn(&scraper::ElementRef) -> bool,
{
    let mut parts = Vec::new();
    let mut current = start_element.next_sibling();
    while let Some(node) = current {
        if let Some(el) = scraper::ElementRef::wrap(node) {
            if stop_predicate(&el) {
                break;
            }
            let text: String = el.text().collect();
            let text: String = text.chars().filter(|&c| c != '§').collect();
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                parts.push(trimmed.to_string());
            }
        }
        current = node.next_sibling();
    }
    collapse_whitespace(&parts.join(" "))
}

/// Collect text from siblings after an element until the next h2/h3 heading.
fn collect_text_from_element(el: scraper::ElementRef) -> Option<String> {
    let mut current = el.next_sibling();
    let mut parts = Vec::new();
    while let Some(node) = current {
        if let Some(sibling_el) = scraper::ElementRef::wrap(node) {
            if sibling_el.value().name() == "h2" || sibling_el.value().name() == "h3" {
                break;
            }
            let text: String = sibling_el.text().collect();
            if !text.trim().is_empty() {
                parts.push(text.trim().to_string());
            }
        } else if let Some(t) = node.value().as_text() {
            if !t.trim().is_empty() {
                parts.push(t.trim().to_string());
            }
        }
        current = node.next_sibling();
    }
    if parts.is_empty() {
        None
    } else {
        Some(collapse_whitespace(&parts.join(" ")))
    }
}

/// Strip rustdoc anchor character '§' from heading text.
fn strip_heading_text(text: &str) -> String {
    text.trim()
        .chars()
        .filter(|&c| c != '§')
        .collect::<String>()
        .trim()
        .to_string()
}

fn collapse_whitespace(text: &str) -> String {
    text.chars()
        .filter(|&c| c != '§')
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn main() -> Result<()> {
    let cli = Cli::parse();

    match cli.command {
        Commands::Fetch {
            name,
            version,
            git,
            branch,
            features,
            verbose,
        } => {
            cmd_fetch(
                &name,
                version.as_deref(),
                git.as_deref(),
                &branch,
                features.as_deref(),
                verbose,
            )?;
        }
        Commands::Read { ref_id, path } => {
            cmd_read(&ref_id, path.as_deref())?;
        }
        Commands::List => {
            cmd_list()?;
        }
    }

    Ok(())
}
