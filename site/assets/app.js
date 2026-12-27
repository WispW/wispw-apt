(function () {
  "use strict";

  const list = document.getElementById("package-list");
  const summary = document.getElementById("package-summary");
  const isLocalPreview = ["127.0.0.1", "localhost"].includes(
    window.location.hostname
  );

  const fallback = [
    {
      Package: "hostnamefetch",
      Version: "2026.11.24.1-1",
      Description: "Neofetch-style system information tool with a hostname banner.",
      variants: [{ arch: "all", filename: "" }]
    }
  ];

  function escapeHtml(value) {
    return String(value || "").replace(/[&<>"']/g, function (char) {
      return {
        "&": "&amp;",
        "<": "&lt;",
        ">": "&gt;",
        '"': "&quot;",
        "'": "&#39;"
      }[char];
    });
  }

  function parsePackages(text) {
    return text
      .trim()
      .split(/\n\s*\n/)
      .filter(Boolean)
      .map(function (block) {
        const fields = {};
        let current = "";

        block.split("\n").forEach(function (line) {
          if (/^\s/.test(line) && current) {
            if (current !== "Description") {
              fields[current] += " " + line.trim();
            }
            return;
          }

          const match = line.match(/^([^:]+):\s*(.*)$/);
          if (!match) {
            return;
          }

          current = match[1];
          fields[current] = match[2];
        });

        return fields;
      })
      .filter(function (pkg) {
        return pkg.Package && pkg.Version;
      });
  }

  function groupPackages(packages) {
    const groups = new Map();

    packages.forEach(function (pkg) {
      const key = pkg.Package + "\u0000" + pkg.Version;
      let group = groups.get(key);

      if (!group) {
        group = {
          Package: pkg.Package,
          Version: pkg.Version,
          Description: pkg.Description || "No description provided.",
          variants: []
        };
        groups.set(key, group);
      }

      const arch = pkg.Architecture || "all";
      const filename = pkg.Filename || "";
      const exists = group.variants.some(function (variant) {
        return variant.arch === arch && variant.filename === filename;
      });

      if (!exists) {
        group.variants.push({ arch: arch, filename: filename });
      }
    });

    return Array.from(groups.values()).sort(function (a, b) {
      return (
        a.Package.localeCompare(b.Package) ||
        a.Version.localeCompare(b.Version)
      );
    });
  }

  function renderPackages(entries) {
    if (!entries.length) {
      summary.textContent = "当前索引没有软件包。";
      list.innerHTML = "";
      return;
    }

    list.innerHTML = entries
      .map(function (entry, index) {
        const name = escapeHtml(entry.Package);
        const version = escapeHtml(entry.Version);
        const description = escapeHtml(
          entry.Description || "No description provided."
        );
        const command = "sudo apt install " + entry.Package;
        const variants =
          entry.variants && entry.variants.length
            ? entry.variants
            : [{ arch: "all", filename: "" }];
        const singleFilename =
          variants.length === 1 ? variants[0].filename : "";
        const nameMarkup = singleFilename
          ? '<a href="' + escapeHtml(singleFilename) + '">' + name + "</a>"
          : name;
        const archMarkup = variants
          .map(function (variant) {
            const label = escapeHtml(variant.arch);
            return variant.filename
              ? '<a href="' +
                  escapeHtml(variant.filename) +
                  '">' +
                  label +
                  "</a>"
              : label;
          })
          .join(" · ");

        return (
          '<article class="package-row" data-package-row>' +
          '<span class="package-index">' + String(index + 1).padStart(2, "0") + "</span>" +
          '<div class="package-main">' +
          "<h3>" + nameMarkup + "</h3>" +
          '<p class="package-description">' + description + "</p>" +
          "</div>" +
          '<div class="package-meta">' +
          "<span>" + version + "</span>" +
          "<span>" + archMarkup + "</span>" +
          "</div>" +
          '<div class="package-action">' +
          "<code>" + escapeHtml(command) + "</code>" +
          '<button class="copy-button copy-compact" type="button" data-copy-value="' +
          escapeHtml(command) +
          '">复制</button>' +
          "</div>" +
          "</article>"
        );
      })
      .join("");

    summary.textContent =
      entries.length + " 个软件包 · stable / main";
  }

  function parseArchitectures(releaseText) {
    const match = releaseText.match(/^Architectures:[ \t]*(.+)$/m);
    if (!match) {
      return [];
    }

    return Array.from(
      new Set(
        match[1]
          .trim()
          .split(/\s+/)
          .filter(Boolean)
      )
    );
  }

  async function fetchText(path) {
    const response = await fetch(path, { cache: "no-store" });
    if (!response.ok) {
      throw new Error("HTTP " + response.status);
    }
    return response.text();
  }

  async function loadPackages() {
    try {
      const releaseText = await fetchText("dists/stable/Release");
      const architectures = parseArchitectures(releaseText);
      const indexes = ["all"].concat(
        architectures.filter(function (arch) {
          return arch !== "all";
        })
      );
      const contents = await Promise.all(
        indexes.map(function (arch) {
          return fetchText("dists/stable/main/binary-" + arch + "/Packages");
        })
      );
      const seen = new Set();
      const merged = [];

      contents.forEach(function (text) {
        parsePackages(text).forEach(function (pkg) {
          const arch = pkg.Architecture || "all";
          const key = [pkg.Package, pkg.Version, arch].join("\u0000");
          if (seen.has(key)) {
            return;
          }
          seen.add(key);
          merged.push(pkg);
        });
      });

      renderPackages(groupPackages(merged));
    } catch (error) {
      renderPackages(fallback);
      summary.textContent = isLocalPreview
        ? "本地预览 · 示例索引"
        : "软件包索引读取失败";
    }
  }

  async function copyText(text) {
    if (navigator.clipboard && window.isSecureContext) {
      await navigator.clipboard.writeText(text);
      return;
    }

    const textarea = document.createElement("textarea");
    textarea.value = text;
    textarea.setAttribute("readonly", "");
    textarea.style.position = "fixed";
    textarea.style.opacity = "0";
    document.body.appendChild(textarea);
    textarea.select();
    document.execCommand("copy");
    textarea.remove();
  }

  document.addEventListener("click", async function (event) {
    const button = event.target.closest(
      "button[data-copy-target], button[data-copy-value]"
    );

    if (!button) {
      return;
    }

    const target = button.dataset.copyTarget
      ? document.getElementById(button.dataset.copyTarget)
      : null;
    const text = button.dataset.copyValue || (target ? target.innerText : "");
    const original = button.textContent;

    try {
      await copyText(text);
      button.textContent = "已复制";
      button.classList.add("is-copied");
      window.setTimeout(function () {
        button.textContent = original;
        button.classList.remove("is-copied");
      }, 1600);
    } catch (error) {
      button.textContent = "复制失败";
      window.setTimeout(function () {
        button.textContent = original;
      }, 1600);
    }
  });

  loadPackages();
})();
