# Mixtube

[Mixtube](https://www.ytlite.cc/) is a free music and video player for iPhone, iPad, and Mac. Save songs on a Mac and send them to iPhone on the same Wi-Fi. Those songs play offline on both.

[Mixtube for Mac](https://www.ytlite.cc/mac.html) · [Send songs from Mac to iPhone](https://www.ytlite.cc/mac-to-iphone.html)

Repo and package ids may still say `YTLite` / `ytlite`.

| Path | Role |
|------|------|
| [`app/`](app/) | Android (Compose) |
| [`ios/`](ios/) | iOS (SwiftUI) — see [`ios/README.md`](ios/README.md) |
| [`website/`](website/) | Marketing / support site (static) — GitHub Pages |
| [`prd/`](prd/) | Product specs — start at [`prd/ANDROID_FEATURE_INDEX.md`](prd/ANDROID_FEATURE_INDEX.md) |
| [`supabase/`](supabase/) | Shared cloud schema |
| [`shared/resolution/`](shared/resolution/) | Cross-platform JS stream-resolver bridge assets |

iOS MVP priorities: [`prd/IOS_MVP_SCOPE.md`](prd/IOS_MVP_SCOPE.md).

## Website (GitHub Pages)

Static files live in [`website/`](website/) (landing, privacy, terms, support).

**Production URL:** [https://www.ytlite.cc/](https://www.ytlite.cc/)  
**Contact:** [diasjayanthasumith@gmail.com](mailto:diasjayanthasumith@gmail.com)

> Use **www** for HTTPS links until GitHub Pages provisions a valid certificate for the apex (`ytlite.cc` currently serves `*.github.io`, which Safari flags as “Connection Is Not Private”).

### Enable Pages + custom domain

1. GitHub → **Settings → Pages**
2. **Build and deployment → Source** 必须选 **GitHub Actions**（不要选 “Deploy from a branch”）
3. 打开 **Actions** → 工作流 **Deploy website to GitHub Pages** → **Run workflow**（选 `ios` 分支）
4. **Custom domain** = `ytlite.cc` → Save → 等 DNS check 变绿 → 勾选 **Enforce HTTPS**

若打开站点看到的是仓库 README（路径表 `app/` `ios/`…），说明 Pages 仍在发布**分支根目录**，请回到步骤 2 改为 GitHub Actions 并手动跑一次 workflow。

正式站内容来自 [`website/`](website/)（落地页等），不是根目录 README。

### DNS (`ytlite.cc`)

| Type | Host | Value |
|------|------|-------|
| A | `@` | `185.199.108.153` |
| A | `@` | `185.199.109.153` |
| A | `@` | `185.199.110.153` |
| A | `@` | `185.199.111.153` |
| CNAME | `www` | `<owner>.github.io` |

Repo includes [`website/CNAME`](website/CNAME) (`ytlite.cc`) so the published site keeps the custom domain.

Local preview:

```bash
cd website && python3 -m http.server 8080
# open http://127.0.0.1:8080/
```

Replace the Google Play CTA on the landing page when that listing goes live. App Store ID: `6739496571`.
