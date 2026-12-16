(function(){
const MAP = {
'zh-Hant': {
'反馈与支持':'回饋與支援',
'告诉我们哪里出了问题，或你希望看到什么。选几个下拉菜单，我们会生成一份格式整齐的 GitHub Issue。':'告訴我們哪裡出了問題，或你希望看到什麼。選幾個下拉選單，我們會產生一份格式整齊的 GitHub Issue。',
'开始填写 ↓':'開始填寫 ↓','你想反馈什么？':'你想回饋什麼？','也可以直接在网址后面加关键词，例如 report.html#crash':'也可以直接在網址後面加關鍵詞，例如 report.html#crash',
'Bug 报告':'Bug 回報','功能不对、行为异常':'功能不對、行為異常','崩溃':'崩潰','闪退、黑屏、卡死':'閃退、黑屏、卡死','功能建议':'功能建議','想要的新功能':'想要的新功能','翻译问题':'翻譯問題','界面语言不对':'介面語言不對','其他反馈':'其他回饋',
'细节':'細節','这些信息会填进 Issue，方便我们定位问题。':'這些資訊會填進 Issue，方便我們定位問題。','问题类型':'問題類型','Minecraft 版本':'Minecraft 版本','macOS 版本':'macOS 版本','芯片':'晶片','渲染后端':'渲染後端','复现频率':'重現頻率','发生了什么 / 你希望什么':'發生了什麼 / 你希望什麼',
'描述一下你遇到的情况，或者你想要的…':'描述一下你遇到的情況，或者你想要的…','在 GitHub 上创建 Issue ↗':'在 GitHub 上建立 Issue ↗','复制内容':'複製內容','先搜一下已有 issue':'先搜一下已有 issue','预览将要提交的 Issue':'預覽將要提交的 Issue',
'每次都会':'每次都會','有时会':'有時會','只遇到过一次':'只遇過一次','不适用':'不適用','不确定':'不確定',
'已复制':'已複製','先看看有没有人提过':'先看看有沒有人提過','关闭':'關閉','在 GitHub 搜索 ↗':'在 GitHub 搜尋 ↗','正在搜索…':'正在搜尋…','输入关键词后会自动搜索…':'輸入關鍵詞後會自動搜尋…',
'没有找到相关 issue。可以改个关键词，或直接点下面的按钮创建。':'沒有找到相關 issue。可以改個關鍵詞，或直接點下面的按鈕建立。',
'输入关键词，比如：闪退 1.26.66':'輸入關鍵詞，例如：閃退 1.26.66',
'按关键词搜 GitHub Issues（不是语义搜索——换个说法可能搜不到，可以修改关键词再试）。':'按關鍵詞搜 GitHub Issues（不是語意搜尋——換個說法可能搜不到，可以修改關鍵詞再試）。',
'下载最新版':'下載最新版','GitHub 仓库 ↗':'GitHub 倉庫 ↗','关于这个项目':'關於這個專案','项目介绍与构建说明':'專案介紹與建置說明','架构':'架構','构建':'建置','隐私政策':'隱私權政策','分发与版本':'分發與版本','开源许可':'開源授權','遇到问题？':'遇到問題？','报告问题 →':'回報問題 →',
'选几个下拉菜单，自动生成一份排版整齐的 GitHub Issue。':'選幾個下拉選單，自動產生一份排版整齊的 GitHub Issue。',
'在 Apple Silicon 上原生运行 Minecraft 基岩版 —— 不用虚拟机，不用 Google Play，不经过启动器登录界面。':'在 Apple Silicon 上原生執行 Minecraft 基岩版 —— 不用虛擬機，不用 Google Play，不經過啟動器登入介面。'
},
'en': {
'反馈与支持':'Feedback & Support',
'告诉我们哪里出了问题，或你希望看到什么。选几个下拉菜单，我们会生成一份格式整齐的 GitHub Issue。':'Tell us what went wrong or what you would like to see. Pick a few options below and we will generate a tidy GitHub Issue.',
'开始填写 ↓':'Start filling ↓','你想反馈什么？':'What would you like to report?','也可以直接在网址后面加关键词，例如 report.html#crash':'You can also append keywords to the URL, e.g. report.html#crash',
'Bug 报告':'Bug report','功能不对、行为异常':'Something is wrong or behaves oddly','崩溃':'Crash','闪退、黑屏、卡死':'Crashes, black screens, freezes','功能建议':'Feature request','想要的新功能':'A new feature you would like','翻译问题':'Translation','界面语言不对':'UI language is wrong','其他反馈':'Anything else',
'细节':'Details','这些信息会填进 Issue，方便我们定位问题。':'These details will be filled into the Issue to help us diagnose it.','问题类型':'Issue type','Minecraft 版本':'Minecraft version','macOS 版本':'macOS version','芯片':'Chip','渲染后端':'Renderer','复现频率':'Reproduction frequency','发生了什么 / 你希望什么':'What happened / what do you want?',
'描述一下你遇到的情况，或者你想要的…':'Describe what happened, or what you want…','在 GitHub 上创建 Issue ↗':'Create Issue on GitHub ↗','复制内容':'Copy content','先搜一下已有 issue':'Search existing issues first','预览将要提交的 Issue':'Preview the Issue to submit',
'每次都会':'Every time','有时会':'Sometimes','只遇到过一次':'Once','不适用':'N/A','不确定':'Not sure',
'已复制':'Copied','先看看有没有人提过':'Search existing issues','关闭':'Close','在 GitHub 搜索 ↗':'Search on GitHub ↗','正在搜索…':'Searching…','输入关键词后会自动搜索…':'Type a keyword to search…',
'没有找到相关 issue。可以改个关键词，或直接点下面的按钮创建。':'No matching issues found. Try another keyword, or create one with the button below.',
'输入关键词，比如：闪退 1.26.66':'Search keywords, e.g. crash 1.26.66',
'按关键词搜 GitHub Issues（不是语义搜索——换个说法可能搜不到，可以修改关键词再试）。':'Search GitHub Issues by keyword (not semantic — a different wording may not match; edit the keyword and try again).',
'下载最新版':'Download latest','GitHub 仓库 ↗':'GitHub repository ↗','关于这个项目':'About this project','项目介绍与构建说明':'Intro and build instructions','架构':'Architecture','构建':'Build','隐私政策':'Privacy Policy','分发与版本':'Distribution & versions','开源许可':'Open-source licenses','遇到问题？':'Problems?','报告问题 →':'Report an issue →',
'选几个下拉菜单，自动生成一份排版整齐的 GitHub Issue。':'Pick a few options and generate a tidy GitHub Issue.',
'在 Apple Silicon 上原生运行 Minecraft 基岩版 —— 不用虚拟机，不用 Google Play，不经过启动器登录界面。':'Run Minecraft Bedrock Edition natively on Apple Silicon — no VM, no Google Play, no launcher login screen.',
'需要登录 GitHub 账号才能创建 Issue；如果还没登录，GitHub 会带你登录，登录后会回到已经填好内容的 Issue 页面。截图：登录后在 GitHub 的正文框里**直接拖入或粘贴图片**即可，GitHub 会自动上传。':'You need a GitHub account to create an Issue. If not signed in, GitHub will ask you to sign in and then return to the pre-filled Issue. Screenshots: once signed in, drag or paste an image into the GitHub text field — GitHub uploads it automatically.',
'点这个按钮会打开 GitHub 的 Issue 表单 —— 字段都是独立的下拉菜单和输入框，已按上面的选择预填好。需要登录 GitHub 账号；未登录时 GitHub 会带你登录，登录后回到已填好的 Issue 页面。截图：登录后在 GitHub 正文框里**直接拖入或粘贴图片**即可自动上传。':'This opens the GitHub Issue form — its fields are dropdowns and inputs, pre-filled from your choices above. You need a GitHub account; GitHub sends you to sign in and returns to the pre-filled Issue. Screenshots: drag or paste images into the GitHub text field once signed in.',
'Minecraft on macOS · SilentStudio · 本页面为开源项目反馈入口，与 Mojang Synergies AB 及 Microsoft 无关。':'Minecraft on macOS · SilentStudio · Open-source feedback page; not affiliated with Mojang Synergies AB or Microsoft.',
'© SilentStudio · SilentCodeTeams · 本产品与 Mojang Synergies AB 及 Microsoft 无关。Minecraft 是 Mojang Synergies AB 的商标。':'© SilentStudio · SilentCodeTeams · Not affiliated with Mojang Synergies AB or Microsoft. Minecraft is a trademark of Mojang Synergies AB.'
},
'ja': {},
'fr': {},
'de': {},
'ru': {},
'es': {},
'it': {}
};
function norm(s){return (s||'').replace(/\s+/g,' ').trim();}
const keyByNorm = {}; Object.keys(MAP['en']).forEach(k=>keyByNorm[norm(k)]=k);
window.siteLang = (new URLSearchParams(location.search)).get('lang') || localStorage.getItem('siteLang') || (navigator.language.startsWith('zh') ? (navigator.language.includes('Hant')||navigator.language.includes('TW')||navigator.language.includes('HK') ? 'zh-Hant':'zh-Hans') : 'en');
if(!MAP[window.siteLang]) window.siteLang='en';
function tr(s){ const k=keyByNorm[norm(s)]; return ((MAP[window.siteLang] && MAP[window.siteLang][k]) || MAP.en[k] || s); }
window.siteTR = tr;
window.applySiteLang = function(){
  const w=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT,null);
  let n; while((n=w.nextNode())){
    if(n.parentElement && (n.parentElement.tagName==='SCRIPT'||n.parentElement.tagName==='STYLE')) continue;
    const t=norm(n.nodeValue); if(!t) continue; const k=keyByNorm[t]; if(!k) continue;
    const tgt=((MAP[window.siteLang]||{})[k] || MAP.en[k]); if(!tgt) continue;
    n.nodeValue=n.nodeValue.replace(/^\s*/,'')+''; n.nodeValue = n.nodeValue.replace(t, tgt);
  }
  document.querySelectorAll('[placeholder]').forEach(el=>{ const t=norm(el.getAttribute('placeholder')); const k=keyByNorm[t]; const tgt=((MAP[window.siteLang]||{})[k] || MAP.en[k]); if(k&&tgt) el.setAttribute('placeholder',tgt); });
  document.documentElement.lang=window.siteLang;
};
window.setSiteLang=function(l){ if(!MAP[l])return; window.siteLang=l; localStorage.setItem('siteLang',l); const u=new URL(location.href); u.searchParams.set('lang',l); history.replaceState(null,'',u); window.applySiteLang(); };
window.SITE_LANGS=['zh-Hans','zh-Hant','en','ja','fr','de','ru','es','it'];
})();