# 審查紀錄

## 2026-11-21 第一次完整安全審查

- Codex：Zook 帳號 Waifdance，gpt-6.2-astra，思考強度 high，約 156,862 token。範圍：整個 repo（commit c391a79）。
- 修正後的例行複審已於同日補跑，見下方「第二輪」。
- 回歸測試：`supabase/tests/regression.sql`，12 組全部通過。

### 已修正（commit f43e3e0）
| 來源 | 問題 | 修法 |
|---|---|---|
| Codex＋Claude | 登入失敗回傳剩餘次數，可判斷帳號是否存在 | 失敗一律回同樣訊息 |
| Codex | 同時登入可繞過錯 5 次鎖定；改密碼競態 | 登入、改密碼鎖住帳號列 |
| Codex | 設定碼可被同時用兩次 | 原子消耗 |
| Codex | 同時移除最後兩位管理員；重設密碼可用於自己 | 鎖表；禁止重設自己 |
| Codex＋Claude | LINE 綁定碼可暴力嘗試、非密碼學亂數、可重複兌換 | 密碼學亂數、原子消耗、個人與全域限流、解除綁定撤銷碼 |
| Codex | cron token 空字串可能通過 | 要求 32 字元以上 |
| Codex | 未排班者可掃碼打卡並被計薪；活動結束隔天仍可簽到 | 只限當天錄取者；隔天只能簽退 |
| Codex | 錄取名額、時段重疊在同時操作時可超額；改班次不重查重疊 | 鎖班次與人員列；改班次檢查重疊 |
| Codex | 無班次的活動報名可夾帶別場班次 | 一律驗證 |
| Codex | 契約確認的是伺服器當下重產的文字；條款變動不重簽；舊簽文被覆蓋 | 雜湊比對、契約歷史、活動或雇主條款變動自動失效並重新通知 |
| Codex | 契約逐班時薪，計薪卻整場同一時薪 | 每天用當天錄取班次的時薪 |
| Codex | 有錯誤（如低於最低工資）仍可發布 | 有「須處理」問題不能發布 |
| Codex | 通知同時發送可能重複；5xx 永久失敗 | sending 領取、最多重試 3 次 |
| Codex | LINE 錯綁會外洩實發金額 | 通知不含金額 |
| Codex | 證件調閱稽核失敗仍給連結 | 先寫紀錄再給連結 |
| Codex | 跨夜班列印顯示負工時；工讀生明細回傳內部備註 | 伺服器算淨分鐘；不回傳備註 |
| Codex | 匯款 CSV 用活動發薪日而非單張發薪日 | 改用單張；排除無帳號或帳戶待核者 |
| Codex | 管理頁第三方 QR 腳本無完整性檢查 | 加 SRI |
| Claude | 匯款 CSV、每日匯出試算表可被公式注入 | 加前綴防護 |

### 未修，需要決策或較大改版
| 問題 | 原因 |
|---|---|
| 預設密碼（生日）登入即可改匯款帳戶 | 使用者指定的登入方式；目前以「帳戶待核」排除於匯款清單作緩解 |
| 有報名連結即可冒用未建檔者身分註冊 | 需要人工核身流程；目前以「新登錄人員」提醒核對 |
| 同日跨活動、每週 40 小時的加班合併計算 | 計薪引擎需改為以雇主、勞工、日、週彙總 |
| 休息日／例假以連續天數推估；國定假日未出勤的照給工資 | 需要約定班表與例假日設定 |
| 同日多段出勤；滿 4 小時自動扣休息 | 需改出勤資料結構 |
| 勞保依天數乘日額，未依加退保區間 | 需加退保紀錄 |
| 已發布薪資單不可變版本 | 需版本表與更正流程 |
| 每日匯出使用 secret key | 建議改為專用唯讀匯出函式與權杖 |
| 上傳檔案位元組驗證、孤兒檔、併發替換；Webhook 事件去重；通知全文保存；匯出快照 | 風險較低，排後續 |

### Claude 獨立發現、Codex 未提
- `legacy_rows`、`legacy_norm` 仍保存匯入時的原始個資（身分證、帳號、地址）副本，資料已在正式表中。2026-11-21 經使用者確認後刪除（各 185 列）。

## 2026-11-21 第二輪：修正後例行複審

- Codex：預設帳號，gpt-6.2-sol，思考強度 medium，約 146,243 token。範圍：`git diff c391a79..63baa13`。
- 回歸測試改寫為 13 組，全部通過。單一交易測不到雙連線併發，併發部分靠統一鎖定順序（報名 → 班次 → 人員）與 advisory lock。

### 已修正
| 問題 | 修法 |
|---|---|
| 本人在活動上的「須處理」問題（如未成年）不擋發布 | 發布與核對共用判定：薪資單、本人在該活動或全域的錯誤都擋 |
| 匯款 CSV 用畫面上的舊資料；帳戶核對後仍用薪資單快照 | 下載時呼叫 `admin_payout` 取當下資料；缺發薪日、帳號格式錯、帳戶待核、戶名不符一律排除並列出原因 |
| 改班與錄取的競態（降名額、同人不同班同時移動） | 改班先鎖報名、班次、人員後才檢查；錄取同順序並依固定順序處理批次 |
| 條款更新與簽署的競態；錄取在取鎖前讀契約狀態 | 簽署時共享鎖住活動、雇主、班次；錄取先鎖報名 |
| 一般編輯（備註、名額、無關欄位）就讓契約失效；已結束活動仍會失效 | 只比對實際契約全文雜湊；已結束活動不失效 |
| 重送確認覆寫簽署時間；舊簽文可能遺失 | 同版重送回傳原結果；失效時若無歷史先保存舊簽文 |
| 班次時薪蓋掉人員設定；缺時薪借用別天費率 | 優先順序：當天班次時薪 → 人員設定 → 活動預設；都沒有時標「須處理」；錄取不再把班次時薪寫入人員設定 |
| LINE 限流計數競態；發碼、兌換、解除可死鎖 | 共用 advisory lock |
| 管理員移除與登入／改密碼可能死鎖 | 改用 advisory lock，取鎖後重新驗證 |
| 通知卡在 sending、超過 3 次、429 未送也計次、舊結果覆寫新領取 | 排程也回收逾時項目；以 claim 比對；只計實際送出；429 後未送的釋放回佇列 |
| CSV 帳號欄引號未跳脫；缺單張發薪日時套用活動日期；試算表公式防護未涵蓋前導空白 | 標準 CSV 序列化；缺發薪日排除；防護涵蓋前導空白 |
| QR 狀態頁讓不能簽到的人看到簽到按鈕 | 狀態回傳 `block`，前端直接說明 |

### 判斷不是問題
- 「工讀生薪資單仍回傳出勤備註」：查資料庫，`payroll_payslip` 已不含 `a.note`；Codex 指到的是管理端 `admin_attendance`，管理員本來就要看備註。

## 2026-11-22 管理員密碼下限 10 → 8

- Codex：預設帳號，gpt-6.2-sol，思考強度 high，約 60,958 token。範圍：`git diff HEAD~1..HEAD`（四個管理員密碼入口、管理端文字、測試）。
- 已修正：第 14 組補「更改我的密碼」7 拒絕、8 接受；三個手動輸入表單改以 `Array.from(...).length` 計算字元數，與資料庫一致（表情符號不再被算成兩個字）。
- 回歸測試 14 組（含新增 14g、14h）全部通過。

## 2026-11-23 報名必須上傳身分證正反面與存摺封面

- 資料庫：`payroll_apply` 寫入報名前檢查三項證件（`person_missing_docs`），回傳 `missing_docs`。
- 網頁：報名頁缺證件時顯示上傳區塊；登錄後的上傳頁三項傳完才能繼續。
- 回歸測試 15 組全部通過（新增第 15 組）。
- **Codex 審查尚未執行**：所有帳號額度低於 20%（Waifdance 9%、預設帳號 0%）。使用者 2026-11-23 指示「先部署後補審」，額度恢復後要補跑，範圍 `git diff 82c41a6^..82c41a6`（說明檔：payroll-brief4）。

## 待補審：發薪日模式（指定日期 / 結束後 N 天）— 2026-11-23
- 範圍：admin_create_event、admin_update_event（pay_date 與 pay_within_days 互斥、套用到薪資單）、web/admin.html 發薪設定、regression 第 16 組
- 狀態：Codex 額度用完（exit 3），使用者指示先部署後補審；額度恢復後以 sol（medium）審查此 commit

## 待補審：班表行事曆＋預設指定發薪日 — 2026-11-23
- 範圍：新增 admin_calendar（STABLE、需管理員 token、區間上限 62 天）、web/admin.html 班表頁（全部／單一活動、上下月、年月選擇）、發薪方式預設改指定日期、regression 第 17 組
- 狀態：使用者指示先部署後補審；額度恢復後以 sol（medium）審查此 commit

## 待補審（安全相關，sol high）：舊表證件一次性匯入 — 2026-11-23
- 範圍：docs Edge Function 新增 legacy_import（以一次性匯入金鑰驗證，金鑰 SHA-256 雜湊存 app_settings、7 天到期；只補系統沒有的證件、不覆蓋）、doc_import_ok（僅 service role 可執行）、apps-script/import-documents.gs
- 狀態：使用者指示先部署後補審；額度恢復後審查此 commit

## 待補審（個資匯出，sol high）：加保名冊 Excel 匯出 — 2026-11-23
- 範圍：admin_roster（STABLE、需管理員 token、狀態白名單、上限 5,000 列）、admin_log_export（匯出前先寫 audit_log，失敗不產生檔案）、web/admin.html 加保名冊頁與自製 XLSX 產生器（文字欄一律字串、不依賴外部套件）、regression 第 18 組
- 狀態：先部署後補審；額度恢復後審查此 commit

## 待補審（含個資，sol high）：資料夾全部舊表暫存匯入 — 2026-11-23
- 範圍：legacy_sheets 暫存表（RLS、無對外權限，整理後刪除）、docs Edge Function 新增 legacy_sheet 與 legacy_import 的 check_only、apps-script/import-documents.gs 改為整個資料夾（分段存進度、自動接續觸發器）
- 狀態：先部署後補審

## 待補審（資料匯入，sol medium）：資料夾 260 份舊表匯入 — 2026-11-24
- 範圍：supabase/LEGACY-IMPORT.md 所述規則（一次性 SQL，已執行並刪除暫存）；apps-script/import-documents.gs 修正 importDocuments 逾時時引用未定義變數
- 狀態：先部署後補審

## 待補審（計薪規則，sol high）：簽到退提示與表定計薪 — 2026-11-24
- 範圍：attendance 新增表定時段、提示與核准欄位；payroll_clock 加 p_ack（提早到、遲到、超時須本人確認並存原文）；att_pay_in/att_pay_out/att_minutes（提早不計、超時待核准，核准後照實際）；payroll_compute、admin_attendance、payroll_payslip 改用 att_minutes；admin_approve_attendance；前台確認畫面、後台核准按鈕；regression 第 19 組
- 同批：舊表證件改存 300px／5KB 內縮圖＋雲端原檔 ID（docs Edge Function、people_documents.drive_file_id、後台人員頁顯示縮圖）
- 狀態：先部署後補審
- 2026-11-24 更新：使用者改定「1＋2」：舊證件只存雲端檔案 ID（path 可空，Edge Function legacy_link、legacy_unlink_copies 已把 796 筆複本改成連結並刪檔）；本人上傳在瀏覽器壓到 1000px／約 50KB；後台「資料已核對」呼叫 verify_docs 降成 500px／約 8KB 存證圖並刪原檔。先前 5KB 縮圖方案作廢。
- 2026-11-24 再更新：使用者要舊證件也能直接看縮圖（約 8KB）。Edge Function 新增 legacy_thumb_todo（列出只有連結的雲端檔案 ID）、legacy_thumb（收 Apps Script 從 Google 雲端取得的 500px 縮圖，一次最多 5 張，壓到 ≤9KB、上限 16KB，存成 `-lthumb-`，保留 drive_file_id、設 downgraded_at，只更新仍為 path null 的列）；Apps Script 新增 importThumbs／testThumb；後台舊表證件顯示縮圖並連到雲端原檔。新增部分索引 people_documents_link_only_idx。合成圖測試通過；狀態：先部署後補審。
- 2026-11-24 Codex 安全審查（Zook 帳號 Waifdance，gpt-6.2-sol，high，約 70,931 token）：1 高 4 中 2 低，未發現匯入金鑰繞過。已修：①請求本文上限 8MB、縮圖批次超過 5 筆拒收、base64 長度上限、解碼前讀 JPEG／PNG 寬高（>1200 拒收）；②本人上傳 confirm 後清掉同類別殘留的 `-lthumb-` 檔，縮圖寫入回應出錯時先確認未被引用才刪；③清單查詢加 ID_KINDS、逐筆回傳 stored／partial／error，Apps Script 跑完一輪後從頭再補，最多 3 輪；④Apps Script 加 LockService 防重疊、連續出錯 5 次停止自動接續、配額用完（含運算時間）3 小時後再跑；⑤confirm 只接受 upload_url 核發的檔名格式（擋縮圖、存證圖路徑）；⑥縮圖簽發失敗時退回雲端原檔連結；⑦優先保留 500px（≤16KB 即收），壓不下才退 420px（沒有完全照建議只調畫質：避免約一成縮圖因超過 16KB 被拒）。Edge Function 第 13 版，合成圖測試通過。

## 待補審（登入密碼規則，sol high）：工讀生密碼最短改為 7 個字 — 2026-11-25
- 範圍：payroll_change_password 最短長度 8 → 7（使用者要求：預設密碼是民國生日 7 碼，自己改密碼也要能用 7 位數）；前台更改密碼頁 minlength 與提示；regression 第 20 組。管理員密碼仍至少 8 個字。登入錯 5 次鎖 15 分鐘不變。
- 測試：第 20 組（6 字拒絕、舊密碼錯拒絕、7 字成功、新密碼可登入）通過。
- 2026-11-25 Codex 安全審查（gpt-6.2-sol，high）：1 中 2 低。已修：①改密碼時猜舊密碼與登入共用錯誤次數，錯 5 次鎖 15 分鐘（鎖定中輸入正確也拒絕），前台顯示鎖定訊息；②前台用 Array.from 計字數，與資料庫一致；③第 20 組補「舊密碼錯誤被拒」與「改密碼猜錯 5 次被鎖」。管理員 7 字拒絕已在第 14 組。測試通過。

## 批次發佈（使用者指示）— 2026-11-25
- 使用者要求：除「12/31 麗寶跨年活動」「YAMAHA CUP 台中站(總決賽)」「12月富邦球賽」（三場都還沒有薪資單）外，所有活動的薪資單改為已發佈。
- 以 SQL 批次發佈 3,372 張（沿用 admin_set_status 的規則：有金額、沒有未處理錯誤），稽核紀錄 detail.bulk = legacy_publish_2026-11-25；這批觸發的 LINE 通知全部標為 skipped（過去的薪資不通知）。
- 仍為草稿 16 張：8 張沒有金額、8 張有未處理的錯誤（實際數字以查詢為準）。
- 同日使用者指示：先前已發佈 973 張留下的 843 則待寄薪資通知也一併標為 skipped；目前沒有待寄的薪資通知。之後新發佈的薪資單照常通知。
- 同日使用者指示：已結束、沒有任何薪資單的活動設為已結案。新增 events.closed_at／closed_by，admin_overview 回傳 closed_at，後台 closed_at 有值即顯示已結案；稽核 action = event_closed。
- 同日使用者指示：仍有草稿薪資單的 8 場已結束活動也設為已結案（closed_at，稽核 reason = closed_with_drafts）；那 16 張草稿維持草稿。
- 同日使用者指示：金額偏高（amount_check）的 8 張草稿標為已處理並發佈（稽核 bulk = amount_check_approved_2026-11-25），通知標 skipped。剩 8 張草稿皆為沒有金額。

## 待補審（登入，sol high）：登入容忍全形字 — 2026-11-25
- 起因：工讀生用正確生日密碼登不進去，帳號錯誤次數為 0，推測身分證字號欄打成全形字後被前端濾掉。
- 前端：身分證字號輸入先轉半形再過濾；送出前檢查格式與檢查碼（只提示格式，不透露帳號是否存在）；登入失敗訊息加提示。
- 後端：新增 public.halfwidth（撤銷 public/anon/authenticated 執行權）；payroll_login 身分證字號轉半形、去空白符號、轉大寫；密碼先原樣比對，不符且含全形時再比對半形版本，只算一次錯誤。regression 第 21 組。
- 2026-11-25 Codex 安全審查（gpt-6.2-sol，high）：3 中 2 低，全部修正：①登入失敗一律回 invalid（不存在、密碼錯、已鎖定都一樣），鎖定路徑也做一次同成本雜湊；②全形轉半形只用在仍用預設生日密碼的帳號，每次只比對一次；③身分證字號只去空白、轉半形與大寫，不刪其他符號，前端不再截斷成 10 碼（既有 3,260 筆證號皆為標準格式、無重複鍵）；④functions.sql 補 halfwidth 撤權語句；⑤前端第二碼只收 1/2/8/9/A–D，數字分支驗檢查碼。
- 同日使用者要求：工讀生登入與改密碼錯誤上限 5 → 10 次（鎖 15 分鐘不變），前台文字同步。管理員登入未改。regression 第 1、20、22 組更新；臨時測試通過。

## 待補審（帳號開通與個資，sol high）：缺生日者自行開通、補齊資料才能看薪資 — 2026-11-25
- 使用者要求：缺生日但有身分證字號的人，登入時重走補資料流程；缺證件照片或匯款資料的人，補齊後才能查詢薪資。本人驗證方式由使用者選定：姓名＋匯款帳號末 5 碼或手機。
- 後端：payroll_claim（僅 anon 可執行；查無此人、已有密碼、不符、鎖定一律回 mismatch；錯 10 次鎖 15 分鐘；姓名去空白並把「黄」視同「黃」；手機比對後 9 碼；成功後寫生日、預設密碼、consent_at，開 self_claimed 待處理請管理員核對生日）。person_incomplete；payroll_my_payslips 回 incomplete 且不給薪資單；payroll_payslip 回 incomplete。
- 前端：登入頁「補生日開通帳號」入口與表單；缺資料時導到我的資料頁，列出要補的項目與「查看我的薪資」按鈕。
- 影響：目前有已發佈薪資單的 2,624 人中，1,207 人缺證件或匯款資料，補齊前看不到薪資。
- 測試：regression 第 23、24 組（臨時測試通過）。
- 2026-11-25 Codex 安全審查（gpt-6.2-sol，high）：1 高 5 中 1 低。已修：手機正規化為 09 開頭 10 碼完整比對、拒絕空姓名、只開放「沒有密碼且沒有生日」的資料列、稽核記錄驗證方式、前端忽略離開頁面後才回來的開通回應。待使用者決定：①（高）開通後立即可看薪資，建議改為管理員核准後才開放薪資；②（中）匿名者可用他人證號觸發 15 分鐘鎖定、時間差可能洩漏帳號狀態，需整體限流（未做）；③（中）閘門以證件紀錄存在為準，紀錄只由伺服器確認上傳或舊表匯入建立，暫不改。
- 同日：已結案、發薪日空白的 235 場活動改為「活動結束後 30 天」，空白發薪日的薪資單同步補上；結束未滿 30 天者設 closed_at 維持已結案。
- 同日：後台所有有表頭的表格加上仿 Excel 篩選排序（排序、值勾選、搜尋、清除），重繪後保留條件；瀏覽器實測通過。
- 2026-11-25 使用者決定：自行開通後維持立即可看薪資，不加管理員核准（已知悉冒名風險）。
- 2026-11-25 使用者指示：name_mismatch 中「舊表姓名＝系統姓名＋備註」的 41 筆標為已處理（稽核 issues_resolved）。系統姓名帶備註的 70 人整理給使用者核對，尚未修改。
- 2026-11-25 使用者指示：系統姓名帶備註、可直接清掉的 46 人改成乾淨姓名（先前報 44 人，實際排除 C 組 4 人後為 46 人）。原備註存到新欄位 people.admin_note（後台人員頁顯示），稽核 person_name_cleaned 記新舊姓名；清完後與舊表相符的 name_mismatch 同步標為已處理。A 組 20 人、C 組未改。
- 同日使用者指示：A 組沒有薪資單、備註為「取消／缺席」的 14 人姓名改乾淨，備註存 admin_note。剩 10 人姓名帶備註待核對。
- 同日使用者指示：姓名註記取消／缺席／兩人混一筆的 5 人，薪資單（各 1 張，共 11,042 元）改為作廢，稽核 payslip_void。姓名尚未修改。
- 同日使用者指示：上述 5 人姓名也改乾淨（其中一筆原為兩人姓名混在一起，改為第一人姓名，另一人姓名保留在備註）。
- 同日使用者指示：另 4 人姓名改乾淨（同名不同人可並存），備註存 admin_note；相符的 name_mismatch／payee_not_self 標為已處理。匯到他人帳戶的 payee_not_self 保留；另 1 人待看身分證影本。（紀錄不寫真實姓名，名單見資料庫 audit_log action = person_name_cleaned）
- 2026-11-26 AI 匯入：後台新增「AI 匯入」頁（`admin_ai_import`，預覽／確認兩段）＋ claude.ai 匯入台（`ai-import/index.html`，私人 artifact）。匯入台用 Claude 判斷欄位，表單個資只在頁面內處理；「匯入到後台」把匯入碼放在網址 # 後，後台讀到即移除，仍需按確認才寫入。regression 第 26 組。
  - Codex 審查兩輪（gpt-6-luna，xhigh；Zook Waifdance 約 187k token、預設帳號約 167k token）。已修：預覽與確認綁定同一份資料、換表清除舊活動、AI 只能讀使用者指定的表、遮蔽改為只放行格式、金額看不懂不當 0、重複欄位對應、日期嚴格解析與 62 天上限、負實發（計算與表上）、帳號長度、既有人補帳號開 bank_changed、班別去重、全錯人員仍可匯入班別、匯入碼大小上限、登出清除、人數缺漏不再補 1、過期檢查回應不卡按鈕、複製長度上限。
  - 未改（理由）：截圖與對話文字會交給 Claude（使用者要的功能，畫面已告知）；匯入碼／一鍵連結本身含個資（只在本人瀏覽器間傳遞，不經伺服器，畫面標示勿轉傳）；同表並行匯入靠 events.source_key 唯一約束擋下；登入前重新整理會遺失帶入的資料（重按一次即可）。
- 2026-11-26 巡檢第一輪（扮使用者走流程）使用者選修 1、3、4、5、6、8：發布步驟標出「資料不齊、發布後看不到」的人並可用 LINE 提醒補資料（admin_remind_incomplete，notifications kind docs，一人一場一天一次，送出前以最新缺項重寫訊息）；薪資單發布通知附上仍缺的資料；產生薪資單時同日他場出勤開 same_day_other_event；人員頁「參加過的活動」；出勤編輯框加重算與倍率說明；手機活動列表改卡片；管理員設結案但發薪日未到仍顯示待發薪。regression 第 27 組。
  - Codex 審查（gpt-6-luna，medium，預設帳號約 38k token）：已修送出前重算缺項、文案涵蓋草稿、同日警示去重、通知類型中文標籤、跨活動提醒測試。「constraint 未更新」不成立（資料庫已更新並經第 27 組實際寫入），補進 functions.sql。
  - 第 2 項（逾期草稿）、第 7 項（測試活動）使用者未選。同日兩場且兩邊都有薪資單的 9 組（皆舊資料）交使用者人工核對。
- 2026-11-26 巡檢第二輪，使用者選修 1–7：加保名冊超過 5,000 筆時停用匯出並顯示實際總數，預設工作日期起為 31 天前；窄螢幕點列表自動捲到明細；發布步驟先查 LINE 狀態，未設定時不顯示 LINE 提醒並說明，新增「下載缺資料名單（含電話）」（admin_log_export kind missing_docs，admin_event 帶 phone）；薪資發放頁逾期優先排序與待辦／30 天內／全部卡片切換；招募名單同日多班次顯示時間與崗位；登入頁顯示聯絡窗口（app_settings contact_info，公司資料可填，公開 RPC payroll_contact 只回這一項）；報名表銀行選單自動帶代碼、第一頁加準備清單。regression 第 28 組。
  - Codex 審查（gpt-6-luna，medium，Zook Waifdance 約 73k token）：已修聯絡窗口超長時公司資料仍被部分更新（改為先驗證）、28a 改依電話比對、補名冊 total 與部分更新測試。前端互動（LINE 狀態分支、捲動、排序）沒有自動化測試，靠巡檢走流程驗證。
- 2026-11-26 巡檢第三輪，使用者選修「AI 匯入加同名提醒」：`admin_ai_import` 建新活動時，預覽回傳 similar（同名忽略空白與大小寫、日期重疊，含已封存，最多 5 筆）；後台顯示提醒，可改成加到該場，須勾選確認才能另建；寫入時伺服器也擋，要帶 allow_similar 才建（錯誤 similar_event）。regression 第 29 組。重複的 2 場空活動使用者選擇不處理。
  - Codex 審查（gpt-6-luna，medium，預設帳號約 49k token）：已修只在前端擋（改為伺服器也擋）、換碼／換目標／重新檢查時重置勾選、補寫入閘門與無結束日測試。
- 2026-11-26 巡檢 18:03，使用者選修 1–6：核對頁把沒有金額的草稿算待處理、0 張薪資單時不再說「可以到發布」、發布頁標「沒有金額，不能發布」；LINE 未設定時等待中通知標「不會送出」、測試訊息停用；薪資發放清單分批顯示、30 天內近的在前、已發布未到發薪日標「待匯款」；招募額滿標籤、批次超額警告、活動列表「招募中」（admin_overview 帶 recruiting）；窄螢幕明細右下「返回名單」、分割欄不再截表格；側欄與各頁數字口徑說明、AI 匯入「匯入到」加搜尋。regression 第 30 組。
  - Codex 審查（gpt-6-luna，medium）：已修沒有金額只限草稿、LINE 統計卡說明固定顯示、30b 改為明確設值檢查。國定假日補假日與 2027 最低工資需使用者提供公告數字，未改；「30 天內」金額含測試活動「測試1」屬資料問題，未改。
- 2026-11-26 新人登不進去（使用者回報截圖）＋巡檢 20:08 第 2、3 項：原因是報名連結點開後網址立即清掉報名碼，只存在分頁 sessionStorage，從 LINE 轉 Safari、重新整理或轉傳就丟失，登入頁沒有「第一次報名」，提示又寫「第一次登入密碼是生日」。修正：報名碼留在網址（只清簽到碼，加 no-referrer）；登入頁改「合作過的夥伴，密碼預設是生日」、加「第一次合作？還沒有帳號」說明、登入失敗提醒新朋友要先報名；報名頁班次全額滿或沒有班次時收起「第一次報名」；登入後缺證件頁首提示；後台人員清單標「證件未齊」「未報名」（admin_people 帶 apps，證件數不含照片）。regression 第 31 組。
  - Codex 審查（gpt-6-luna，medium）：已修無班次仍可報名、無效簽到碼與報名碼同時存在時顯示簽到錯誤、兩個標籤可同時顯示、加 no-referrer。報名碼留在網址：報名碼原本就公開貼在群組，只能看公開活動資訊，報名須登入，判斷可接受。第 31 組未補照片案例（證件數改為只算三種 kind，由 SQL 條件直接保證）。
- 2026-11-26 休息照常給薪（使用者決定）：合約仍寫休息不計入工時，但公司照常給薪。payroll_compute 時薪制每天另列 paid_break「休息時間（照常給薪）」，按當日時薪 ×1，不計入工時與加班門檻；日薪制不加；同日兩段之間的空檔不給薪。只影響之後新算的薪資單，既有草稿與已發布都不動。工讀生逐日卡片與後台設定文字同步。regression 第 10 組金額更新（3825／3995）並加 10c。另：額滿報名頁收掉「基本資料只要填一次」說明。
  - Codex 審查（gpt-6-luna，medium）：已修逐日卡片把合計休息（含兩段空檔）都標成照常給薪的誤導文字。巡檢發現 10c 別名 i 與宣告變數撞名，已改為 it。
- 2026-11-26 AI 匯入台支援上傳檔案（使用者要求）：Excel／CSV／TSV／ODS 用 SheetJS 在頁面內解析，AI 只透過 read_sheet（新增 file 參數）看遮蔽後的標題與樣本；PDF 前 5 頁轉圖片、Word 表格在頁面內處理而一般文字附給 Claude、txt／md／json 文字附給 Claude；HEIC、舊版 .doc 擋下並說明。artifact 版本 4。
  - Codex 審查（gpt-6-luna，medium）：已修標題列只給前 40 字並遮數字串、標題列含 email 也擋、錯誤訊息不回顯內容、附件內文的試算表連結不授權讀表、文字檔編碼與大小檢查、SheetJS 只解析前 3001 列與分頁上限、PDF 先檢查圖片額度並處理轉圖失敗、Word 10MB 上限。截圖／PDF／文件一般文字交給 Claude 屬使用者已接受的範圍。
- 2026-11-26 活動設定儲存失敗訊息與班次日期（使用者截圖回報，選修 2、3）：活動日期只設一天、班次排到其他日期時，存時薪／休息／投保薪資被日期檢查擋下卻顯示「請確認都是數字」。改為 evErr() 說出真正原因；admin_save_shifts 新增或修改班次時日期在活動期間外回 outside_event 並提示先編輯活動日期。regression 第 32 組。
  - Codex 審查（gpt-6-luna，medium）：end_date 為 null 全系統一律視為單日，維持；寫入班次的另一路徑 AI 匯入原本已有同樣檢查；第 32 組用的測試活動是單日，條件成立。
- 2026-11-26 打卡 QR 獨立分享頁（使用者要求）：後台簽到 QR 下方「產生獨立打卡頁（給現場工讀生）」，產生 qr.html#s=分享碼，讓沒有督導的活動把每分鐘更換的打卡 QR 交給資深工讀生開。checkin_shares 只存雜湊、一場只有一條有效、活動結束隔天 24:00 失效、可停用、重新產生舊的失效、寫稽核；工讀生掃碼後仍須登入。regression 第 33 組。
  - Codex 安全審查（gpt-6-luna，xhigh，預設帳號約 94k token）：checkin_make_code 經查實際 ACL 本來就不開放 anon，仍明確 revoke 並加測試；已修活動日期提前後舊連結仍有效（取碼與狀態依目前活動日期重算）、封存時停用連結且取消封存不復活、封存時狀態顯示無效。未改：匿名取碼沒有 IP 限流（分享碼 192 位元不可猜，頁面每分鐘取一次），記為已知風險。
- 2026-11-26 新人自行建檔（使用者要求：登入頁直接開放，身分證字號＋Email 驗證；寄件帳號 w63068925；身分證只驗格式與後台看證件核對）：登入頁「第一次合作？建立帳號」→ 身分證＋Email 收 6 位數驗證碼（10 分鐘、5 次）→ 30 分鐘一次性建檔票 → 填基本資料（Email 用驗證過的）→ 上傳證件；後台開 new_registration。payroll_signup_start／verify、signup_verifications、signup_attempts；寄信由 pg_net 呼叫 w63068925 的 Apps Script（apps-script/signup-mail.gs），請求只帶 HMAC 簽章。regression 第 34 組。
  - Codex 安全審查（gpt-6-luna，xhigh）：已修每 IP 一小時 10 次（含「已有帳號」查詢，降低身分證列舉）、advisory lock 讓限額不被並行繞過、URL／密鑰空字串視為未設定、寄信密鑰不進 pg_net 佇列（改 HMAC，Apps Script 驗簽與 10 分鐘時效）。未改：Email 驗證無法證明身分證持有人（使用者選擇的模式，已在系統裡的人無法被搶占，新建檔一律開待核對）；寄信失敗沒有追蹤（使用者可 60 秒後重寄）；6 位數驗證碼雜湊未用外部密鑰 HMAC（線上有 5 次上限）。巡檢指出 pg_net 佇列表 PUBLIC 可讀：屬 Supabase 管理、net.http_post 依賴此權限無法收回，net schema 未對外開放，佇列只剩信箱、驗證碼（10 分鐘、用後作廢）與簽章。
- 2026-11-26 巡檢 22:07，使用者選修 1–3：發布確認說明不會收到 LINE 通知的人數（LINE 狀態未確認前不能按確定）；錄取與薪資單發布通知只替已綁 LINE 的人排入，既有待送且本人未綁定的 127 筆改為 skipped not_linked；加保名冊未指定活動時排除已封存活動、同日兩場警示不比對已封存活動。「建檔專用」活動待新人建檔上線後由使用者關閉。regression 第 35 組。
  - Codex 審查（gpt-6-luna，medium）：已修 LINE 狀態載入前可確認發布。未改：名冊超過 5000 筆時截斷邊界排序（既有行為，超量時已停用匯出）；錄取後才綁 LINE 的人不補送錄取通知（接受）。
- 2026-11-26 寄信設定：後台「設定 › 公司資料 › 新人建檔驗證信」填 Apps Script 網址與共用密鑰（admin_mail_settings，密鑰只寫不讀、先驗證全部欄位才寫入、稽核不記值）。Apps Script 專案「沃克思薪資-建檔驗證信」已由 w63068925 部署（執行身分：我、存取：所有人），MAIL_KEY 由使用者貼入指令碼屬性；網址已寫入 app_settings。regression 第 36 組。
  - Codex 安全審查（gpt-6-luna，xhigh，Zook Waifdance，預設帳號額度不足）：已修部分寫入（網址對、密鑰錯時網址仍被存）、明確 revoke public.setting(text)（實際 ACL 本來就不開放 anon，巡檢另以 anon 角色驗證 12 個用到 setting() 的函式都是 definer 不受影響）、密鑰欄位改為不被瀏覽器當密碼保存。
- 2026-11-26 LINE 通知上線（使用者要求代為設定）：改用主官方帳號「沃克思活動團隊」（@ss168899／@733toutk，2,209 位好友，輕用量每月 200 則）。使用者決定 Webhook 改接薪資系統（原 Make 網址另存 seed/line-webhook-before.txt）；回應設定維持原樣（原說明要關自動回應是錯的，已改）。使用者的 LINE 登入沒有該頻道的 Developers 權限，改用 LINE_CHANNEL_ID＋LINE_CHANNEL_SECRET 換 15 分鐘無狀態 token（使用者自行貼入 Supabase Secrets）。函式：加好友與一般聊天不回覆，只處理整則為 6 位數的綁定碼。後台已顯示「已連線」。
  - Codex 安全審查（gpt-6-luna，xhigh）：已修換 token 失敗時通知被標永久失敗（改回 503 走重試）、並行換 token 只換一次、狀態欄位分開 Channel ID 與長期 token、設定說明加「確認 Webhook 為啟用」。未改：綁定成功但回覆失敗不重送（網站上看得到已綁定）；原 Make 整合中斷（使用者決定）；line_bind 既有 too_many 限制。
- 2026-11-26 證件畫質（使用者選：舊證件改存清楚版＋核對後不再縮小）：docs 函式「資料已核對」只記錄核對人與時間，不再縮成 500px 存證圖；新增 legacy_hd_todo／legacy_hd，Apps Script importHdThumbs 把 6,390 張 500px／8KB 舊縮圖換成 1200px 約 60KB（最多 120KB）並刪掉舊縮圖；本人重新上傳時一併清掉舊表縮圖與清楚版。後台按鈕條件與文字同步。
  - Codex 審查（gpt-6-luna，medium）：已修更新後重讀確認再刪檔（避免本人同時重新上傳留下孤兒檔）、刪不掉的檔案記進稽核 cleanup_needed、Apps Script 跑完 3 輪仍有換不到的照實回報、personId 完整 UUID 檢查、只有舊表證件的人也能按「資料已核對」。
- 2026-11-27 舊證件清楚版：巡檢發現換圖期間 docs 函式約四成請求 546（Edge Function 資源上限）。改為 Google 給的 JPEG ≤70KB 直接存、否則只壓兩次（目標 70KB，最多 110KB），每次請求 1 張；失敗的會在後續輪次重試。
- 2026-11-27 現金發薪（使用者決定：記在每張薪資單、紙本簽收單拍照上傳＋管理員按已發放、領現金仍要存摺、不拆分）：payslips.pay_method／cash_paid_at／cash_paid_by、payout_receipts；admin_set_pay_method、admin_mark_cash_paid、admin_payout_receipts，admin_payout 只匯出轉帳並另列 cash_rows；docs 函式 receipt_upload_url／confirm／view（私有 documents/receipts/活動ID/，查看留紀錄）；後台「發薪」步驟勾選改方式、標已發放、列印現金簽收單（身分證遮蔽）、上傳簽收單照片；薪資發放頁「現金待發放」算待辦；工讀生薪資單顯示現金發放。regression 第 37 組。
  - Codex 安全審查（gpt-6-luna，xhigh）：已修已發放的現金單重算會遺失發放紀錄（改為已發放不重算）、取消發放限已發布並拒絕 null、標已發放前須該活動已上傳簽收單、收據檢視先開視窗避免被擋、改回轉帳且無帳號時重開缺帳戶問題。未改：收據放在私有 documents bucket 的 receipts/ 路徑（審查以為要獨立 bucket，屬 brief 用語誤會）。
- 2026-11-27 刪除／停用人員（使用者決定：沒薪資紀錄才能刪）：沒有薪資單與出勤的人可永久刪除（輸入完整身分證字號＋按兩次確認；admin_delete_person 只給 service_role，docs 函式 delete_person 刪資料後清掉該人資料夾所有檔案，稽核只存遮蔽身分證）；有紀錄的只能停用（admin_set_person_disabled：不能登入、刪 session 與 LINE 綁定碼、名單預設不顯示、可恢復）。regression 第 38 組。
  - Codex 安全審查（gpt-6-luna，xhigh）：已修停用者可經補生日開通取得 session（payroll_claim 與 payroll_session_person 都擋停用）、停用前的 LINE 綁定碼仍可用（停用時刪碼、line_bind 擋停用）、檔案刪除失敗仍報成功（分頁列檔、失敗回報待清理並記稽核）、補 cascade 與權限斷言（外鍵經查 sessions／event_staff／people_documents／applications／line_link_codes／notifications 皆 ON DELETE CASCADE，data_issues 先刪，payslips／attendance 有紀錄即拒絕）。
- 2026-11-27 證件清楚版優先順序（使用者同意）：Google 每日抓圖額度用完後換圖暫停，改成每 3 小時先換「招募中、即將開始或 7 天內結束的活動」裡報名或出勤者的證件（legacy_hd_priority_ids，只給 service_role；docs 函式 legacy_hd_todo 加 priority），再跑一般進度。目前優先名單 101 張。
  - Codex 審查（gpt-6-luna，medium）：已修優先名單取得失敗時只記錄後照跑一般進度、優先批次逐張送並檢查時間預算、優先名單每 3 小時最多抓一次（換不到的不會每輪重抓浪費額度）。未改：名單上限 200 筆無分頁（超過的由一般進度補上）；「即將開始」不設日期上限（所有未結束活動都算）。
- 2026-11-28 報名方式三種模式（使用者決定三種都做，在設定頁切換並附說明）：設定 › 報名方式（全站）。名單制 pool：報名連結不列班次，管理員在報名與錄取點班次「排入／移出」（admin_assign，沿用名額與時段衝突檢查）；方案制 plans：勾班次建立方案（可設方案名額），報名連結只列方案單選、整組報名，整組錄取（admin_decide_plan）；自選＋專屬連結 pick（原本做法，預設）：勾班次產生專屬連結，只看得到那幾班且整組報名。recruit_plans 表、applications.plan_id、join_target 讓所有報名碼函式接受方案連結、停用或刪班後連結失效。另加「報名前必須綁定 LINE」開關（LINE 沒設定好不能打開）。錄取通知：有綁 LINE 發 LINE，有 Email 另寄 Email（mail_flush 經 w63068925 的 Apps Script，notifications.channel；一天最多 75 封，含建檔驗證信合計 95 封內）。regression 第 39 組。
  - Codex 安全審查（gpt-6-luna，xhigh，預設帳號約 234k token）：已修已錄取的方案報名可經自選主連結清掉方案（鎖定報名列並擋改報）、後台逐班錄取可繞過整組與方案名額（admin_decide 擋方案報名，只能走 admin_decide_plan）、Email 簽章欄位以 | 串接可重新切割改收件人（改簽各欄位 SHA-256＋nonce，收件人嚴格格式）、10 分鐘內可重送（nonce 一次性，Apps Script 以 Lock＋Cache 擋）、排進 HTTP 佇列就當寄出（改為送出中，看 Apps Script 回應 ok 才算寄出，quota 三小時後重試，其他錯誤滿 3 次轉失敗）、建檔驗證信不受額度限制（兩者共用 mail_quota 鎖與 95 封上限）、LINE 未就緒仍可打開須綁 LINE、契約更新的重新確認通知沒有寄 Email、信件控制字元、第 39 組測試沒真的測到 LINE 批次與刪班。未改：刪班與方案錄取同時進行時鎖定順序相反（只有管理員操作且很少同時發生；死鎖時 Postgres 會中止其中一筆，管理員重按即可）。
  - 測試：第 39 組在資料庫通過；既有第 5／7／15 組與報名、取消報名、LINE 批次、Email 寄送的子集在資料庫通過。完整 39 組因檔案過大未能一次在 SQL 介面執行。
- 2026-11-28 介面風格改為 A「溫暖好客」（使用者從 awesome-design-md 的五個方向中選定；參考 Airbnb DESIGN.md 的配色與元件精神，不使用其名稱、標誌、字型）：後台、工讀生頁、獨立打卡 QR 頁改為白／淺灰底、#222 文字、珊瑚紅 #ff385c 主要按鈕（膠囊形）、14px 圓角卡片、Plus Jakarta Sans（Google Fonts）＋系統中文字型；步驟與分頁維持深色底線。只改 CSS，未動程式邏輯；併入下一次例行審查。
- 2026-11-28 勞動契約第九條改為使用者提供的文字（「本契約為短期性職務代理人契約，自本契約效力僅於第三項所約定之期間，期滿自動終止。」，照原文）。原模板保留為 payroll_contract_text_v2（只供 contract_recheck_app 比對，revoke anon/authenticated），已確認的契約不因換模板失效：資料庫內 31 份已確認契約重新檢查後全部維持有效（測試交易已回滾）。
- 2026-11-28 Email 改為必填（使用者要求）：payroll_clean_profile（建檔與「我的資料」共用）沒填回 no_email，格式改用與寄信相同的嚴格規則（擋掉 | 等字元，最長 120 字）；工讀生頁欄位改為「Email（必填，錄取通知會寄到這裡）」。舊資料沒有 Email 的人，下次修改「我的資料」時要補填；不影響看薪資單與報名。
- 2026-11-28 報名頁加上勞動契約與活動保密條款（使用者決定：報名時同意，錄取不同才再確認）：payroll_contract_preview 依勾選班次／方案產生契約全文，本人勾選同意才能送出；保密條款（payroll_nda_text，文字照使用者提供）必勾。payroll_contract_text 改為呼叫 payroll_contract_text_for(活動, 人, 班次)，遷移時逐筆比對已錄取契約一字不變。contract_recheck_app：錄取的班次與內容和報名時一字不差就直接生效（時間記報名同意時間），否則照舊請本人確認；實質變更仍失效。錄取通知在契約已生效時改說「勞動契約已確認」。後台報名名單顯示「報名時已同意／未同意保密條款」。regression 第 40 組；舊測試改用 pg_temp.tapply（一併同意），整套測試開頭固定報名方式為自選、不須綁 LINE。
  - Codex 審查（gpt-6-luna，medium；第一次審在提交後才跑、看不到差異，改審 commit 7416b90）：已修名單制報名沿用之前的契約同意（每次報名以這一次為準，名單制會清掉）、預覽載入中或失敗時仍可能送出舊雜湊（載入前先清除並鎖住勾選，失敗顯示錯誤）、補測試（取消後重報、名單制清除同意）。未改：自選報名後管理員把設定切成名單制、排入與報名時一字不差的班次時，契約仍以報名時的同意生效（同意的就是同一份全文）。
- 2026-11-28 簽到／簽退確認（使用者要求）：後台按鈕與獨立頁改名「簽到/簽退 QR 碼」；工讀生掃碼後按簽到或簽退會先進確認畫面（顯示現在時間、簽到時間與「還在上班只是又掃一次請按取消」）；payroll_clock 簽到不到 30 分鐘就簽退時伺服器另要求確認（quick_out），避免重複掃碼讓工時歸零。資料庫內以測試交易驗證（已回滾）。
- 2026-11-28 必要項目開關（使用者要求：新報名與補資料的人 LINE 改為必綁；Email、LINE 是否必要讓管理員在後台切換）：設定 › 報名方式新增「Email 必填」（require_email，預設必填）與改名後的「LINE 必須綁定（報名、補資料、上傳證件前）」（沿用 recruit_require_line，目前為開啟）。payroll_clean_profile 依設定決定 Email 是否必填；payroll_update_profile 在要求綁 LINE 而本人未綁時回 need_line；payroll_profile／payroll_event_public 帶出設定讓頁面顯示必填／選填。工讀生頁：我的資料、上傳證件、報名頁在未綁時鎖住證件上傳並顯示綁定步驟，綁好後自動回到原畫面。證件上傳只在頁面上鎖住，Edge Function 未另外擋（業務規則，非安全問題）。regression 第 41 組。
  - Codex 審查（gpt-6-luna，medium，commit 90152db、b7c6450）：已修快速簽退與超時提醒共用確認會漏記超時（同時符合時只跳一次超時提醒並加註「剛簽到」，確認記為 overtime）、設定寫入部分生效（全部欄位先檢查再寫）、補測試第 41g 組與第 42 組（快速簽退、超時交錯）。未補：證件上傳鎖定與綁定後返回原畫面的前端流程測試（以瀏覽器模擬資料檢查）。
- 2026-11-28 報名明細按錄取沒成功時，原因直接顯示在右側明細（原本只在頁面最上方閃過）：時段重疊會說明「同一時段已錄取其他班次（可能是另一場活動）」，方案報名會請改用方案整組錄取。使用者回報的案例為同一人 11/28 04:00–05:00 已在另一場活動錄取。只改前端，併入下次審查。
- 2026-11-28 測試帳號（使用者要求：測試帳號不受同時段限制）：people.is_test；admin_decide／admin_decide_plan 的「同一時段只能錄取一班」對測試帳號不檢查；人員明細新增「標為測試帳號／取消」按鈕（admin_set_person_test，留稽核）。依使用者指示將其測試帳號標為測試帳號。以回滾交易驗證測試帳號可錄取同時段班次。
- 2026-11-28 工讀生保持登入 30 天（使用者要求：同一支手機掃簽到不用每次登入）：登入頁新增「在這支手機保持登入 30 天」（預設勾選，提醒借用手機請取消）；勾選時登入憑證存 localStorage，並呼叫 payroll_remember 把這個 session 延長到 30 天後，之後每次打開網站再延長；不勾則維持原本 8 小時、只存在分頁。登出會清掉兩處並刪除伺服器 session；改密碼仍會登出其他裝置。
- 2026-11-28 QR 頁加「我自己簽到／簽退（用這支手機）」（使用者要求）：後台簽到/簽退 QR 畫面與獨立打卡頁，按鈕連到目前這一分鐘的同一個簽到連結並開新分頁，拿著手機的人用自己的工讀生帳號簽到退，QR 畫面繼續開著。沒有新增權限（與掃 QR 走同一流程）。只改前端。
  - Codex 安全審查（gpt-6-luna，xhigh，commit 98794d0、343cf48、b3b9b9e）：已修沒勾保持登入的 8 小時登入事後也能延長（sessions.remember；只有登入 5 分鐘內選擇保持登入或本來就保持登入的才能延長，且只延長未過期的）、共用手機看不出登入的是誰（簽到畫面顯示「目前登入：姓名　不是你？登出」）、分頁與手機兩處登入不同時默默用其中一個（改為兩處都清掉、請重新登入）。查證不是問題：過期／停用／登出的 session 本來就無法通過 payroll_session_person；is_test 是 NOT NULL DEFAULT false；flash 已用 esc()。接受風險：30 天登入憑證存在 localStorage，若網站被植入惡意腳本可被讀取（保持登入的代價；預設勾選並提示借用手機要取消）。
- 2026-11-28 QR 頁「我自己簽到／簽退」改為在原畫面直接完成（使用者要求）：用這支手機上的工讀生登入（保持登入的憑證）換簽到票並簽到或簽退，結果「姓名：已簽到／已簽退，時間」顯示在 QR 碼下方，QR 碼留在上方繼續給大家掃；需要確認的情況（剛簽到就簽退、提早、遲到、超時）在原地顯示說明與確定／先不要；手機沒登入工讀生帳號才開新分頁去登入。與掃 QR 走同一套伺服器檢查，沒有新增權限。只改前端。
  - Codex 安全審查（gpt-6-luna，xhigh，commit dbeaeb8、95c25e9）：已修確認按鈕可連點造成並行簽到退（前端請求鎖＋payroll_clock 以 advisory lock 序列化同一人）、QR 更新失敗時仍用舊碼（超過 2 分鐘沒更新就不讓自己簽）、共用手機沿用別人的登入（結果顯示姓名並加「不是你？登出這支手機」）。查證沒問題：管理員與工讀生憑證分開、分享連結不含憑證、訊息都有跳脫。未改：在另一個分頁登入、沒勾保持登入時 QR 頁讀不到（畫面已提示勾保持登入）；舊碼接受前兩分鐘與票券 15 分鐘的寬限維持既有設計（掃碼延遲）。
- 2026-11-28 補登出勤與遲到寬限（使用者決定：寬限內算準時；全站預設＋每場可改）：補登出勤改成同一張表直接填上下班時間（下班比上班早視為隔天；滿 4 小時自動帶活動的休息分鐘）。新增遲到寬限：設定 › 報名方式「遲到寬限（全站預設）」0–60 分鐘，各活動「出勤」步驟可另設（空白＝全站）。payroll_clock 在寬限內不跳遲到提醒，並把當下寬限記在 attendance.grace_minutes；att_pay_in 寬限內從表定上班時間起算。已發生的出勤不受之後改設定影響。regression 第 43 組。
  - Codex 審查（gpt-6-luna，medium，commit fdf7bde）：已修補登在瀏覽器時區計算工時（改由 admin_add_attendance_times 在資料庫以台北時間算）、兩次呼叫失敗留空白紀錄（改為單一交易一次完成）、補測試（跨夜下班、滿／未滿 4 小時休息、時間格式錯不建立）。計薪邏輯（提早、核准、寬限 0、寬限回退全站、寬限記在出勤上不回溯）審查確認無誤。
- 2026-11-28 補登出勤改成從這場的人員名單選人（不用輸入身分證；名單外的人才選「其他人」輸入身分證）；已有出勤的人在表格點該列直接改時間（原有功能，加上提示）。只改前端。
- 2026-11-28 修改出勤改成兩個時間欄位（原本的日期時間欄位在沒填下班時要連日期一起選，很難用）：日期沿用這筆出勤，下班不晚於上班算隔天；加「上班帶入表定」「下班帶入表定」按鈕。仍用 admin_set_attendance 存（台北時間）。只改前端。
- 2026-11-28 出勤修改看起來沒生效的原因與 QR 頁打卡名單（使用者回報＋要求）：查證修改其實有存（上班已改成 10:00），但掃碼時的「遲到 N 分」標記沒清、成功訊息在頁首看不到。admin_set_attendance 改了上班／下班時間就清掉對應的提醒標記（原始紀錄留稽核），並清掉已被管理員改成準時但仍留著遲到標記的既有紀錄；右側明細直接顯示「已儲存」。QR 頁（後台與獨立打卡頁）下方新增今日打卡名單：今天有錄取班次或有出勤的人、表定時段、簽到簽退時間與狀態（未簽到／上班中／已簽退），每 15 秒更新、自己簽完立即更新。checkin_roster（內部）、admin_checkin_roster（管理員）、payroll_share_roster（分享碼，檢查同取碼）。只顯示姓名與時間，不含身分證或聯絡資料。
- 2026-11-28 人員權限與角色（使用者要求：設定 › 管理員改名「人員權限」；新增「督導」身分可看今日現場、活動、班表；管理員可新增角色並設定權限）：admin_roles 表（名稱＋權限清單，內建「完整權限」不能改刪）、admins.role_id（第一個帳號自動完整權限，之後新增的預設督導）。權限項目：today、events、event_pay（核對／發布／發薪與金額）、calendar、people、import、roster、payouts、settings；「人員權限」本身只限完整權限。admin_actor(token) 單參數改為只認完整權限（安全預設），各 admin_* 函式改傳所需權限（admin_actor(token, perm)，可用 a|b 表示任一）；admin_overview／admin_event／admin_event_staff 原函式改名 *_core，外層依權限拿掉薪資金額與薪資單。不能把自己降權（避免沒人有完整權限）。後台依權限隱藏選單、活動步驟只顯示招募與出勤、無 people 權限不能看證件；docs 函式 verify_docs／view_url 需 people，簽收單需 payouts（v20）。regression 第 44 組。
- 2026-11-28 出勤修改與 QR 頁打卡名單審查修正（Codex 審查 gpt-6-luna，medium，commit 30e80d8）：已修改時間後提早／超時核准還留著而核准按鈕消失（admin_set_attendance 改為依新時間與表定、寬限重算提早／遲到／超時標記，標記不再成立的核准一併清掉，修改前狀態記進稽核）、跨夜班過午夜後從名單消失（checkin_roster 加入昨天開始、尚未結束的跨夜班）、多個班次合併成一段（逐段列出）、關閉 QR 畫面或分享連結失效後仍在輪詢（停止旗標；後台登入過期、分享連結失效時停止並顯示說明）、改過時間的舊說明仍標「本人確認過的說明」（改標為修改前的說明）。補記：上一版在資料庫另外執行了一次性清理（把已被管理員改成準時但仍留著遲到標記的既有紀錄清掉），該 UPDATE 未放進 repo。regression 第 45 組。
  - Codex 安全審查（gpt-6-luna，xhigh，commit 3cbdb1f，Zook 帳號約 172k token）：已修活動權限讀得到時薪與投保薪資、身分證與電話（admin_recruit／admin_attendance／admin_calendar 改名 *_core，外層與 admin_event／admin_event_staff 經 rbac_redact 依 event_pay、people、settings 遞迴剝除薪資與個資欄位，身分證改遮蔽）、活動權限可改時薪與發薪日（admin_update_event／admin_create_event 無 event_pay 時忽略薪資欄位，admin_save_shifts 保留原班次時薪）、只有今日權限可查任意活動（admin_event_scope_ok：沒有活動權限只能看今天進行中的活動，套用在出勤、人員、QR 碼、分享連結、打卡名單）、overview 帶出統編與聯絡窗口（無 settings 只留名稱）、匯出紀錄任何角色可寫（依種類檢查 roster／events／event_pay／people）、契約內容含工資（admin_contract 改要 event_pay）。補登出勤改用人員 ID（不再需要完整身分證）。後台介面對沒有 event_pay 的角色隱藏時薪、投保薪資、發薪日、班次時薪與契約內容。regression 第 46 組。
- 2026-11-30 前一天提醒的 LINE 文字移除「如果不能出勤，請盡快告訴活動負責人。」（使用者要求；已排入未送的提醒一併更新）。
- 2026-11-30 Email 通知開關（使用者要求：保留 Email 必填開關；另加開關選擇系統是否用 Email 寄錄取／提醒／未簽退／薪資單／通知，放在 LINE 通知旁）：設定新增「Email 通知」分頁（admin_mail_notify，需 settings 權限）：總開關＋五類勾選（錄取、前一天提醒、未簽退、薪資單、補資料提醒），預設只開錄取（維持原本行為）；顯示寄信服務是否設定好、有 Email 人數、近 24 小時寄出數與最近紀錄。mail_kind_on 依設定決定是否排入；前一天提醒與未簽退在排入 LINE 後由 mail_mirror 複製 Email 版（不論有無綁 LINE），薪資單觸發器與「提醒補資料」直接排入 Email。mail_flush 支援五類，額度不夠時依未簽退→提醒→錄取→薪資單→補資料順序，提醒類超過 24 小時不寄，關掉的類別未寄的標為不寄。查證：資料庫 app_settings.mail_key 目前是空的，所以 Email（含錄取信、建檔驗證信）一直沒有真的寄出（等待中 2 封），需使用者在「公司資料 › 新人建檔驗證信」填入與 Apps Script MAIL_KEY 相同的密鑰。regression 第 47 組。
- 2026-11-30 報名與錄取名單改為最新報名的排在最上面（使用者要求）。只改前端。
  - Codex 安全審查（gpt-6-luna，xhigh，commit bfb7cc1、45508e8、ca6165c，Zook 帳號約 244k token）：已修只有今日權限可看昨天已結束的活動（改為今天進行中，或昨天開始且尚未結束的跨夜班）、人員權限看得到薪資金額（admin_person 改名 core，外層依 event_pay 剝除）、只有匯入權限可建立薪資資料與個資（admin_ai_import 另要 people＋event_pay）、概覽與更新活動的回應仍帶發薪日、遮蔽漏掉 has_email／missing、Email 重試換 nonce 可能重寄（改為同一則固定 nonce，Apps Script 寄出成功才記錄，回應遺失時回 dup）。查證不是問題：notify_tick／notify_enqueue_* 在資料庫早已撤銷 anon 執行權（鏡像檔補記撤權）。依設計不改：發薪權限（payouts）看得到實發與銀行帳號、加保名冊（roster）看得到身分證與投保薪資、活動薪資權限（event_pay）核對時看得到收款帳戶——這三個功能本身就需要這些資料；契約內容含公司統編（契約本來就交給工讀生）；Email 已送入 HTTP 佇列的（幾秒內送出）關閉開關後無法收回。regression 第 48 組。
- 2026-11-30 LINE 綁定方式（使用者決定：只保留驗證碼與 LINE 登入，由管理員擇一；選 LINE 登入時保留驗證碼備用入口）：設定 › LINE 通知新增「工讀生綁定 LINE 的方式」（app_settings.line_bind_method，預設驗證碼；LINE 登入沒設好時不能選）。LINE 登入：line Edge Function（v8）login_start 以工讀生登入憑證建立一次性 state（資料庫只存雜湊，10 分鐘、用過即刪、每人最多 5 個）、PKCE（S256）與 nonce，導到 LINE 授權頁（bot_prompt=aggressive 順便邀請加好友）；GET /line/login-callback 取回 state、以授權碼＋verifier 換 id_token，交 LINE verify（含 nonce、比對 aud）後 line_bind_person 綁定，導回網站並回到原畫面（首頁／補資料／上傳證件／報名，join 碼格式檢查）。驗證碼照舊可用。工讀生頁：LINE 登入模式顯示「用 LINE 綁定」與「改用驗證碼」連結，後端回 not_configured 時自動改用驗證碼。後台加 LINE Login 設定步驟與回呼網址。另修 line 函式的管理員檢查改為需 settings 權限（原本單參數只認完整權限）。新增後台「開發歷程」分頁（web/devlog.json，白話說明，之後每次開發加一筆）。regression 第 49 組。尚待使用者在 LINE Developers 建 LINE Login channel（與官方帳號同 Provider）並把 LINE_LOGIN_CHANNEL_ID／SECRET 填進 Supabase。
  - Codex 安全審查（gpt-6-luna，xhigh，commit 03f5715）：已修登入 CSRF（攻擊者用自己的帳號發起 LINE 授權、誘使別人按同意，會把對方的 LINE 綁到攻擊者帳號）：回呼不再直接綁定，line_login_take 只標記已用、line_login_verified 記下 LINE 身分與一次性完成碼雜湊（10 分鐘），導回網站後由 payroll_line_login_finish 確認目前登入的工讀生就是發起綁定的人才綁定（不同人回 mismatch 並記稽核），沒登入時先登入再完成（line 函式 v9）；state 筆數上限改在人員鎖內計算；新增 supabase/migrations/20261130_line_login.sql 記錄 line_login_states 表與新設定列（資料庫已套用，repo 原本只有函式鏡像沒有建表檔）。未補：Edge Function 回呼（換 token、nonce／aud 驗證）的自動化測試需要模擬 LINE API，改在使用者設好 LINE Login channel 後實機測試。regression 第 50 組，第 49 組配合調整。
- 2026-11-30 活動人員資料下載加薪資欄：admin_event_people_export 有 event_pay 權限時每列附 net（該活動未作廢薪資單的實發合計，無薪資單為 null）並回傳 pay，稽核紀錄加 with_pay；後台 Excel 在銀行帳號後加「薪資（實發）」數字欄，無權限不出這欄。regression 第 51 組。
  - Codex 審查（gpt-6-luna，xhigh，commit 97507c0，Zook 帳號約 69k token）：沒有行為問題；補測試：多張薪資單（含草稿、作廢、金額空白）合計與稽核 with_pay（regression 第 51 組）。
- 2026-11-30 「戶名非本人」誤報：舊表匯入（11-23）建立的 payee_not_self 有不少是系統姓名當時帶字尾、之後已更正，或戶名只多了造字說明括號、全形符號、英文拼音。新增 payee_name_norm／payee_is_self（去空白、全形轉半形、去掉內含 +/- 的括號、去掉中文名後的英文拼音；限內部使用不開放 anon），AI 匯入兩處戶名比對改用它；一次性把仍未處理且比對相符的 37 筆標為已處理（audit_log auto_resolve_payee_name）。其餘（戶名是他人、括號是備註、異體字、只有英文名）保留給人工確認。工讀生自己填資料時仍要求戶名與姓名完全相同。regression 第 52 組。
  - Codex 審查（gpt-6-luna，xhigh，commit 632c7e1，Zook 帳號約 79k token）：已修括號內有 +/- 就整段刪除（「(媽媽+爸爸)」會被當成本人）：改為只認每項都是單一中文字的造字說明；已修英文後綴任意刪除（「王小明A」「王小明-」）：改為須以空白隔開、每字至少兩個字母、字數等於中文字數或多一個英文名，且只有英文名不算；已修匯款頁 admin_payout 仍用舊規則（原本刪掉第一個括號以後全部，比新規則更寬）：改用 payee_is_self，結果 17 張薪資單（造字說明／英文拼音）解除 payee_mismatch，2 張戶名帶備註的改為暫停待確認；補測 authenticated 無權限。用新規則重新檢查先前自動結案的 37 筆，全部仍相符，無需重開。已知限制：英文拼音是否真為本人拼音無法驗證，但前面必須是本人完整中文姓名。regression 第 52 組。
- 2026-11-30 今日現場顯示昨天已結束的活動：activeEvents 原本保留 end_date >= 昨天的所有活動（為跨夜班），導致白天班活動結束隔天仍顯示。admin_overview_core 每個活動加 overnight_live（昨天的跨夜班 end_time <= start_time 且尚未下班，條件同 admin_event_scope_ok），前端改為今天在活動期間內或 overnight_live。regression 第 53 組。
  - Codex 審查（gpt-6-luna，medium，commit d81d8a6，Zook 帳號約 56k token）：實作與 admin_event_scope_ok 一致無問題；修測試：跨夜班時間改依執行當下動態產生（避免台北 23:58 後失敗），補已下班的跨夜班應為 false，並以只有今日權限的角色比對清單 overnight_live 與存取判斷一致。
- 2026-11-30 今日現場保留期改為下班後 6 小時（使用者要求，原本下班即消失）：新增 event_live_window（昨天或今天的班次，含跨夜班，下班時間 > 現在 - 6 小時；限內部），admin_event_scope_ok 與 admin_overview_core 共用（overview 欄位改名 shift_window），前端 activeEvents 改用它；活動已在昨天結束時今日現場顯示昨天的出勤。regression 第 53 組改為依現在時間推算的四種情況（下班 7 小時、6 小時 1 分、5 小時、上班中），並比對清單與今日權限存取一致。
  - Codex 審查（gpt-6-luna，xhigh，commit 8856b63，Zook 帳號約 93k token）：已修保留期內「尚未簽到」只看今天班次（admin_event_staff_core 加 yesterday_shift，前端活動已結束時改用昨天班次）、昨天的已簽退列沒標日期（加日期標籤與說明文字）、剛好滿 6 小時就消失（改 >=，補邊界測試）。不改：上班中列出較早日期未簽退的紀錄是原本設計（標「某日未簽退」提醒補登），保留。
- 2026-11-30 活動薪資發放方式（使用者要求：開活動時設定要存摺封面或現金）：events.pay_method（transfer/cash，預設 transfer）。新增 person_needs_bank（有報名轉帳活動或有未作廢轉帳薪資單）、person_missing_docs(uuid, boolean)、payroll_clean_profile(jsonb, text, boolean)（銀行代碼與帳號都空白時可略過；舊的雙參數版本改呼叫新版、仍必填）。payroll_apply 與 payroll_my_application 依該活動判斷是否要存摺；payroll_register 從現金活動連結建檔可不填帳戶；payroll_update_profile 不需要匯款的人可不填；person_incomplete 只在需要匯款時要求帳戶與存摺；payroll_join_info、payroll_profile、admin_overview_core 回傳發薪方式；payslips 新增 BEFORE INSERT 觸發器，現金活動的新薪資單預設 cash。admin_create_event 與 admin_update_event 加 pay_method（需 event_pay，否則剝除）。後台建立與編輯活動加選單；工讀生端建檔、我的資料、上傳證件、報名頁依發薪方式調整必填與說明。regression 第 54 組。
  - Codex 審查（gpt-6-luna，xhigh，commit f14934c，Zook 帳號約 163k token）：已修轉帳活動報名沒檢查匯款帳戶（payroll_apply 對轉帳活動要求有效銀行代碼與帳號，回 missing_bank，前端提示到我的資料填寫）；已修現金活動首次重算薪資單仍建立「沒有匯款帳號」警告（payslip_regenerate 改依觸發器處理後的實際發放方式）；已修現金活動新建檔警告仍要求核對存摺（改寫文字）。查證不是問題：person_missing_docs(uuid) 是 CREATE OR REPLACE 既有函式，原本的權限保留，anon 無法執行（鏡像檔補記撤權並加測試）。待使用者決定：匯款清單是否把「沒有存摺封面」列為暫停原因（最近兩週已發布轉帳薪資單 192 張中 73 張的人沒有存摺影本，多為舊表匯入人員）。測試：tapply 對沒有帳戶的測試人員先補一組帳戶、第 40 組測試人員補帳戶；第 54 組補轉帳活動缺帳戶報名被擋、現金活動不擋、現金活動重算不留缺帳戶警告、匿名權限。
- 2026-12-01 決定：Codex 建議匯款清單把「沒有存摺封面」列為暫停匯款，使用者選擇只提醒不暫停（近兩週已發布的轉帳薪資單約四成屬舊表匯入、沒有存摺影本的人員，暫停會大量卡住匯款）。維持現狀：缺存摺照舊在人員與活動名單顯示「資料不全」提醒，匯款清單不因此暫停。
- 2026-12-01 跨行匯款手續費（使用者要求：華南不扣，其他行扣 15 元）：新增 transfer_fee(bank_code, pay_method)（transfer 且 3 碼代碼且非 008 → 15）、payslip_sync_transfer_fee(slip, allow_published)（只處理 generated、employment、未現金發放；草稿或允許時的已發布；以 people.bank_code 判斷，增刪 payslip_items code=transfer_fee 並以差額調整 deductions、net）。payslip_regenerate 產生後同步，回傳的 net 改讀薪資單實際值。觸發器：payslips AFTER UPDATE OF pay_method（含已發布）、people AFTER UPDATE OF bank_code（只草稿）。人工／匯入薪資單不動。後台發放方式選單文字加註。regression 第 55 組。
  Codex（Zook Waifdance，gpt-6-luna，medium）：只提兩個測試缺口（沒有銀行代碼補上後補扣、四個新函式對 anon/authenticated 的權限），已補進第 55 組並通過。
- 2026-12-01 契約手續費條款與免扣銀行設定：payroll_contract_text_for 第五條依 events.pay_method 改寫（轉帳加「非系統所列免收手續費之銀行扣 15 元」，現金寫現金簽收），加條款前模板保留為 payroll_contract_text_for_v3／payroll_contract_text_v3（revoke），contract_recheck_app 視 v3 為有效；乾跑重驗 99 份已確認契約全部維持有效。trg_event_terms_changed 加 pay_method，改發放方式時已確認契約直接失效要重新確認（Codex 指出 v3 不依發放方式變化）。app_settings.fee_free_banks（預設 008）＋ fee_free_banks()、transfer_fee 改讀名單（STABLE）、payroll_fee_info()（anon，公開手續費與免收代碼）、admin_fee_settings（settings 權限，p_patch 須為物件、free 為 3 碼字串陣列 ≤60，存後重算 generated 草稿）。後台 設定 › 匯款手續費（勾選＋自填代碼）；工讀生端建檔與我的資料顯示免扣銀行（每次重新讀取，失敗時顯示通用提示）。regression 第 56、57 組。Codex（Zook Waifdance，gpt-6-luna，xhigh）4 項全修：v3 契約改發放方式仍有效、非物件 patch 可清空名單、後台不能加清單外代碼、工讀生端名單快取過期／失敗無提示。
- 2026-12-01 決定：已確認舊版契約（無手續費條款）、報名之後轉帳活動且帳戶不在免扣名單的 71 份契約，使用者選擇維持原樣，不要求重新確認。
- 2026-12-01 手續費改 30 元（使用者指定）：新增 transfer_fee_amount()（30，revoke），transfer_fee、payroll_fee_info、admin_fee_settings、契約第五條改讀它；當時無任何 15 元扣款或 15 元版本已確認契約，直接替換不留舊版。Codex（Zook Waifdance，gpt-6-luna，medium）只提權限測試缺口，已把 transfer_fee_amount() 加入 55k。
- 2026-12-01 活動崗位（v1.58）：新表 event_posts（每天、時段可跨夜、人數上限、集合、負責人、備註）、post_assignments、post_notice_state（每人每天最後通知內容）；RLS＋revoke anon/authenticated。函式 post_span、post_person_cover（當天錄取班次 tsmultirange）、post_lines、post_changes、post_clean、post_conflicts（內部，revoke），admin_posts／admin_posts_create／admin_post_update／admin_post_assign／admin_posts_send（events 權限、advisory lock 每活動、audit_log）。排人只限當天錄取、時段需被錄取班次涵蓋、同人不重疊、人數上限，整筆不存；修改崗位只擋新造成的問題。發送：只通知 post_changes；LINE→Email→自行聯絡清單；notifications kind 'post'（kind check、每人每活動每管道一則 pending，2 分鐘內再發更新內容）；mail_flush 加 post、Email 類別可勾選、預設加入 post。回應經 admin_redact（無人員權限看不到電話），通知方式另以 notify_via 回傳。前一天提醒、工讀生 payroll_my_events 用已通知內容；今日現場 today/yesterday_posts；人員匯出加崗位；admin_update_event 日期檢查含崗位。介面：活動新步驟「崗位」、今日現場崗位卡片篩選、班次欄位改稱職務。版本號：devlog.json 每筆加 version（v1.0–v1.58），後台左上角顯示最新版本。regression 第 58 組。Codex（Zook Waifdance，gpt-6-luna，xhigh）6 項：未送達通知改在崗位頁列出（狀態仍於排入佇列時記錄，自行聯絡名單視為已處理）、發送回應遮罩電話、修改崗位不因既有需重排者被擋、通知方式改回傳 notify_via（contact 鍵會被設定權限遮罩）、今日現場跨夜標示、補權限／遮罩／未送達／需重排測試；並發排人靠 advisory lock，未另寫雙連線測試。
- 2026-12-01 完整回歸測試（58 組）從頭到尾跑一次：先 FAIL 2 項，皆為測試本身問題——[13] 報名輔助函式會替測試人員補帳戶（發薪方式那次改的），改為該組先清帳戶再還原；[58ab] 第 46 組把督導改成只有 today 沒還原，改為記下原權限並在該組還原。修正後 PASS 全部 58 組。
- 2026-12-01 v1.59 手機排版（使用者截圖：報名與錄取的班次篩選列斷行、表格標籤被切）：640px 以下 .chips 改單行橫向捲動、td .badge 可換行。只改 CSS，以手機寬度模擬頁截圖確認。
- 2026-12-01 v1.59 補：報名名單表格加 class applist，640px 以下改 grid 卡片（勾選／姓名／契約在第一列，班次標籤整列 flex-wrap 有間距，合作過、同一天其他班加標題）。模擬頁截圖確認。
- 2026-12-02 v1.60 崗位改版（使用者要求）：event_posts 加 shift_id（on delete cascade，時段由班次帶入，trg shift_posts_sync 班次改時間同步）、leader_person_id（須為該班次錄取者，bad_leader）；集合時間地點改 events.meet_time/meet_place（admin_save_event_info 驗證、admin_recruit_core 回傳、post_lines 附在通知）；移除 event_posts.meet_*，舊 leader 文字保留為 leader_legacy。遷移：時段與班次完全相同的綁班次（1 筆），其餘 9 筆測試崗位保留為未選班次（admin_post_assign 回 no_shift）；集合時間搬到活動（實際只有 1 筆時間、沒有地點）。唯一鍵改為 (shift_id, name)。新增 post_member_ok：有班次時必須錄取該班次（Codex 指出同時段別班也能被排）。Codex（Zook Waifdance，gpt-6-luna，medium）4 項：成員資格改驗班次、遷移集合欄位分別補值（實際無遺失，檔案紀錄改正）、舊負責人只改備註不清空（前端只在改選時送 leader_person_id，另提供清除選項）、遷移測試（一次性已執行，以資料查核取代）。會發通知的前端操作加 confirmNotify 確認視窗（錄取／整組錄取／排入／提醒補資料／LINE 測試，以及會使契約失效而觸發通知的修改）。regression 第 58 組改寫（含 58ah–58an）。
- 2026-12-02 跨夜班凌晨簽到修正：完整回歸在 00:12 執行時 [19d] 失敗——payroll_clock 只用今天日期找班次，昨天開始、還沒結束的跨夜班找不到，回 not_scheduled。改為昨天的班次還沒下班時，以昨天為工作日（v_today 改為昨天再取班表）。新增 19i/19j（22:00–23:00 建不出測試班次時略過）。
  Codex（Zook Waifdance，gpt-6-luna，medium）審確認視窗與簽到修正 3 項：崗位「確認發送」已是發送前的確認步驟（先顯示 LINE／Email 則數與額度，按確認才送），不再加視窗；payroll_clock 改為昨天班次已開始且未結束才算昨天（加 s_in <= now），並驗證今天的班不受影響；確認視窗加 Tab 焦點限制、關閉後焦點回原按鈕。完整回歸（00:2x 執行）PASS 全部 58 組。
- 2026-12-03 v1.61：admin_event_core 加 stale（generated、published、employment，payroll_compute 應發與薪資單不同）；出勤／發布提醒、核准時提醒；payDur；手機 attb／attin 版面；拿掉集合（欄位保留，post_lines 不再附）。資料：5 張發布後才核准加班的薪資單改回草稿重算，待管理員重新發布。Codex（預設帳號，gpt-6-luna，medium）1 項：無薪資權限者也會觸發 stale 計算——只算 generated 且已發布的少量薪資單、結果會被遮蔽，影響小，暫不改。第 59 組單獨執行通過；整份回歸未重跑。
- 2026-12-03 v1.62：regression.sql 第 1071–1074 行附近的戶名比對測試改用假名（原字串是否真人未查證；git 舊紀錄仍有）。只改測試，全 59 組以本機 PGlite 在多公司版函式上執行通過；未在正式資料庫重跑。純文字小改，Codex 併下一版審。
- 2026-12-04 v1.63：取消已錄取班次先跳確認視窗（cancelNotify，用最新資料算，讀不到就中止）；payroll_clock 隔天班 2 小時內可前一晚簽到，已簽隔天班者過半夜前的狀態／重複簽到／簽退都照隔天那筆；後台改出勤依表定時間決定日期。測試：19i/19j 改寫、新增 19k–19x（22:05–23:57 才執行）。本機 PGlite 調整時鐘跑 00:00–23:56 共 13 個時刻全過，舊程式 23:30 會失敗；正式資料庫未跑。已知：23:58 跑時 45c 會失敗（測試本身，原有問題）。Gemini（hydrogen-high）額度用完，沒有審到。
  Sonnet 子代理：已修提早簽到後過半夜前不能簽退、19l/19m/19t 測試不夠準、日班改到很晚會選到前一天；接受：19k 起只在晚上執行。
  Codex 第一次（預設帳號，gpt-6-luna，xhigh，約 51k token）：已修提早簽到後重複簽到／查狀態回 not_event_day、確認視窗改用最新資料；不改：sched_in 格式（RPC 固定回 YYYY-MM-DDTHH:MM）。
  Codex 第二次（Zook Waifdance，gpt-6-luna，xhigh，約 59k token）：已修讀不到最新資料時沿用舊資料；不改：20 小時以前未簽退的紀錄不擋新簽到（原有設計，由管理員補登）。
- 2026-12-07 v1.64 錄取通知寫出班表變動（使用者回報同一人 14 分鐘內收到兩則一樣的「你已錄取」：第一則錄取、第二則是後台改早班開始時間讓契約失效後重排的通知，內容看不出改了什麼）。notify_batch、mail_flush 的錄取通知改為和同一人、同活動、同管道上一則已送出的錄取通知比班表（新函式 notify_shift_diff，從上一則內文找「MM/DD（週）HH:MI–HH:MI」開頭的行，不加欄位，免得每天搬家讀欄位出錯）：班表有變寫「班表有更新」＋逐項 舊→新／新增／取消＋目前班表；只有契約要重確認寫「勞動契約內容有更新，班表沒變」；都沒變且契約已確認就 skipped 'unchanged'（後台顯示「內容沒變，不重發」）。LINE 版姓名、活動名、職務改為清掉控制字元（和 Email 一致），site_url 沒設時不再讓整則變 null。回歸新增第 60 組。測試：在排班通本機 PGlite（多公司版，由這份函式產生）跑全部 60 組通過，故意改回舊行為時 60h–60r 會失敗；本檔三個函式在本機舊系統資料表上建立通過；正式資料庫未跑。Gemini 額度用完（到 12/13）。
  Codex（Zook Waifdance，gpt-6-luna，xhigh，約 64k token）與 Sonnet 子代理都找到：LINE 沒清控制字元可偽造班表行、重複的班沒算次數會誤判沒變、site_url 缺少時整則 null——都已修並補 60n、60q、60r、60j2（Email 不重發）。只有 Sonnet 找到：同日同職務多班配錯哪一班改時間——已改成挑開始時間最接近的（60o）。不改：上一則只認 sent（上一則還在送出中時可能重講一次，但不會因上一則最後失敗而漏發，已寫註解）；取消後以同樣班表重新錄取且契約仍有效時不重發（內容沒變）；未確認契約的人改班表不會有新通知（原有行為，不在本次範圍）；通知表約 4,600 筆，多一次查詢不加索引。
  上線（2026-12-07，Sean 同意）：套用前比對正式環境 notify_batch、mail_flush 與上一版完全一致；套用後三個函式內容與本檔一致、anon／authenticated 不能執行；用本案真實班表比對結果只列出改時間的那一班；後台網站已出現「內容沒變，不重發」。
- 2026-12-10 v1.65 設定頁手機排版（使用者截圖：LINE 通知頁文字一字一行、看不到通知明細、設定區超出畫面）：5 個設定分頁的 .split 用 inline style 寫死 grid-template-columns，蓋掉 1080px 以下收成一欄的 @media，手機左欄寬 0。改用 .split.rcol／.split.rcol.rnarrow，@media 一併列入。只改 CSS；本機 375px 實測兩欄皆整寬、頁面不溢出，1280px 右欄 380／360 與原本一致。
  Gemini（Hydrogen）額度用完、Codex 兩個帳號都低於 20%（結束碼 3），只用 Sonnet 子代理審查。Sonnet：已修第一版類別名 side 與左側主選單 .side 撞名（會吃到 sticky、100vh、padding、底色），改名 rcol／rnarrow；確認 @media 優先序正確、其他 inline grid 都是 auto-fill 不受影響。
  上線（2026-12-10，Sean 同意）：推 dc4a914，GitHub Pages 約 30 秒後提供新版（admin.html 有 5 處 rcol、devlog 為 v1.65）。只改前端，沒動資料庫與後台程式。
- 2026-12-11 關閉 Email 通知（Sean 指示）：兩週使用檢查發現 mail_notify 開著但 mail_key 從未設定，Email 一封都沒寄出（52 封錄取通知已逾期、57 封卡在等待）。照 admin_mail_notify 的做法在同一交易內：mail_notify 改 false（類別 accepted,post 保留）、57 封 pending 標成 skipped/disabled、audit_log 記 mail_notify_settings。新通知由 mail_kind_on 擋下，不會再排 Email。要恢復：在後台填寄信密鑰後，到「設定 › Email 通知」重新打開。
- 2026-12-11 v1.66 後台保持登入 30 天（使用者回報後台一直要重新登入；查證後台登入只存在單一分頁 sessionStorage、8 小時，從未有保持登入；Sean 決定 30 天）：admin_sessions.remember、admin_remember（比照 payroll_remember：登入 5 分鐘內或已是保持登入才能延長、每次打開再延長到 30 天後；第一次改成保持登入記稽核 admin_remember）；登入頁「在這台裝置保持登入 30 天」預設勾選，憑證另存 localStorage；登入按鈕送出中防重複（紀錄顯示一次登入同一毫秒送出 3 次）。migration：supabase/migrations/20261211_admin_remember.sql。回歸第 61 組 10 項；上線前以「migration＋第 61 組」在正式資料庫單一交易試跑 PASS 並確認完全回滾。
  Sonnet 子代理：已修登出連線失敗時不清憑證並提示重按（以前會讓伺服器 30 天登入留著）、延長失敗時改回只限分頁並提示、勾選狀態在送出時讀、兩種儲存各自 try、第一次保持登入記稽核、補改密碼後保持登入失效與 admin_login 預設不保持的測試。不改：無絕對期限（與工讀生端一致，Sean 決定「有在用自動延長」；改密碼／重設／移除會撤銷）、分頁與保持登入憑證不一致時不清（新分頁本來就該用這台裝置保持的登入，畫面有顯示帳號）。
  Codex（Zook Waifdance，gpt-6-luna，xhigh，約 137k token；預設帳號 16% 跳過）：已修 localStorage 寫不進時不在伺服器延長、開啟時先延長再載入畫面（避免快到期時清掉憑證）、測試補登入預設 8 小時、開發歷程改寫成「其他裝置的登入會失效」。不改：localStorage 可被同源 XSS 讀取（兩邊都提到；改 HttpOnly cookie 需換掉靜態網站＋PostgREST 架構，屬保持登入功能固有取捨，已告知 Sean）；錯誤鎖定不撤銷既有登入（鎖定是別人亂試密碼造成，不應踢掉本人）；Edge Function 直接呼叫的路徑收到 session 錯誤不清憑證（伺服器會拒絕，下一個 rpc 即清掉）。Gemini 額度用完未跑。
  上線（2026-12-12，Sean 同意）：先套用 migration admin_remember（套用後確認 remember 欄位、函式為 security definer、anon 可執行、假憑證回 session），再推 437093c；GitHub Pages 約 30 秒後提供 v1.66，正式站登入頁有「保持登入 30 天」且預設勾選、主控台無錯誤。實際登入要等管理員下次登入確認。
- 2026-12-12 v1.67 簽到 QR 頁手機被切掉（使用者回報 QR 連結一進去就跳掉）：qr.html 的 html,body 寫死 height:100%，body 又是 flex 垂直置中；v1.5x 起 QR 下方加了今日打卡名單，人數多時內容比螢幕高，置中把活動名稱與 QR 碼推到頁面上方、捲不回去。改成 html{height:100%}、body{min-height:100%}：頁面隨內容變長，內容短時仍置中。後台 QR 畫面在一般頁面流裡，沒有同樣問題。只改 CSS；在正式 QR 頁以手機寬度套用同樣樣式驗證，QR 碼在畫面頂端、名單可往下捲。
  活動當天要用、只改一行 CSS，這次只用 Sonnet 子代理審查（沒跑 Gemini、Codex，併下一版審）：確認改法有效、短內容仍置中、不會因 100vh 在 iOS／LINE 內建瀏覽器多出捲軸。不改：.qr 的 62vh 在橫放時略小（頁面已能捲，不影響使用）；viewport-fit=cover 未處理瀏海安全區（原有問題，非本次範圍）。
  上線（2026-12-12，Sean 同意）：推 7f75ea2，GitHub Pages 約 30 秒後提供新版；正式 QR 頁以手機寬度重新載入，活動名稱與 QR 碼在畫面頂端（不用注入樣式）。只改前端。
- 2026-12-12 v1.68 手機版面三層預防（v1.67 事後檢查）：後台確認視窗 .ncfm 與 QR 頁同樣是「固定全螢幕再置中」，改成遮罩 overflow-y:auto、卡片 margin:auto（長內容可捲到底、短內容置中；不用 safe center，舊版 Safari 不支援）。補正 v1.67 的說法：後台 QR 畫面是全螢幕遮罩，但已用 safe center＋overflow-y:auto，沒有問題。新增 tests/mobile-layout.mjs：靜態檢查寫死螢幕高又置中的寫法；本機伺服器＋假資料（60 人長名單、長活動名）以無頭瀏覽器 320／375 寬打開 qr、index、admin，檢查整頁與元素左右超出、頂端內容看得到、確認視窗長內容能捲到底且不比螢幕寬、短內容置中。現行頁面全部通過；以 v1.67 前的舊頁面跑會抓到 7 項。登入後的後台畫面未實際打開（需登入），只做程式審查。
  Sonnet 子代理：已修完整版 Chrome 寬度不能小於 500（加寬度確認、暫存設定檔）、補動態確認視窗量測、確認假資料真的顯示、CSS 註解干擾、只抓完全在上方的元素、左右邊界、路徑跳脫與 symlink、寫死瀏覽器版本。
  Codex（預設帳號，gpt-6-luna，xhigh，約 88k token）：已修全頁容器（不只 body）與 calc(100vh) 寫法漏判、確認視窗左右邊界、可橫向捲動區域誤報（略過 overflow-x 可捲的容器，另檢查整頁能否左右滑）、瀏覽器快取路徑只支援 macOS ARM。不改：justify-content:center 在橫向 flex 可能誤報（只會多報，不會漏）；頁面層攔截連線而非瀏覽器網路層（目前三頁不會對外連線）。Gemini 額度用完未跑。
- 2026-12-12 v1.69 早退緩衝（Sean 要求，排班通同步加）：events.early_grace_minutes（每場活動，0–60，null 視為 0）、attendance.early_grace_minutes（not null default 0，簽退當下的值）、event_early_grace()（security definer，不開放 anon／authenticated）。att_pay_out：表定下班前 N 分鐘內簽退算到表定下班，但緩衝時段內才簽到的不補；payroll_clock 簽退時讀一次緩衝值，計薪（休息門檻）與存檔用同一個值；admin_set_attendance 只在第一次填下班時取當下設定，改已簽退紀錄保留原值；admin_add_attendance_times 存當下設定（補登沒有表定下班，不影響計薪）；admin_attendance_core 回傳設定；admin_update_event 接受 early_grace_minutes（空白＝0）。後台出勤頁加「早退緩衝（分）」。migration：supabase/migrations/20261212_early_grace.sql。回歸第 62 組；以「migration＋第 42、43、62 組」在正式資料庫單一交易試跑 PASS 並確認完全回滾。
  Sonnet 子代理：已修緩衝時段內才簽到也補到表定下班（只上幾分鐘卻算到表定）、簽退時緩衝值讀兩次。不改：同一天簽退又回來簽到時重疊分鐘可能重算（極少見，超時封頂原本就同樣情況）。
  Codex（Zook Waifdance，gpt-6-luna，xhigh，約 20k token）：補登出勤休息門檻未用緩衝——不改，補登紀錄沒有表定下班，緩衝不會生效，後台修改的休息分鐘由管理員自填。已補測試：緩衝讓計薪跨過 4 小時時休息分鐘與 att_minutes 一致、輸入 0／60／負數／小數。不補：表定下班為空、跨夜（同一套時間比較，程式審查確認）。Gemini 額度用完未跑。
  上線（2026-12-12，Sean 事先同意「審查完沒問題就直接上線」）：套用 migration early_grace，確認 7 個函式與 functions.sql 一致，正式庫再跑第 43、62 組 PASS 並回滾（第 62 組設定與讀取寫在同一敘述會讀到舊值，測試已分開寫）。
  上線確認：GitHub Pages 已提供新版（admin.html 有早退緩衝欄位、devlog 有 v1.69）。
- 2026-12-14 v1.70 加班門檻與契約刪除休息條文（Sean 要求）：events.ot_grace_minutes（not null default 0，check 0–60）、event_ot_grace()（revoke anon／authenticated）。payroll_clock 與 admin_set_attendance 超過表定下班滿「門檻＋1」分才標記超時（掃碼簽退才提示確認），計薪不變；admin_attendance_core 不顯示門檻內未核准的舊超時標記，settings 回傳門檻；admin_update_event 存門檻。契約：payroll_contract_text_for 第三條刪掉休息那一句，上一版保留為 payroll_contract_text_for_v4／payroll_contract_text_v4；新增 contract_v4_match(新版全文, 雜湊)（補回 30–240 分的休息句逐一比對），contract_recheck_app 已確認與報名同意兩條路徑都認上一版。後台出勤設定加「加班門檻（分）」，改休息分鐘不再跳契約重新確認提示。migration 20261214_ot_grace（附 rollback）。regression 第 63 組。Gemini 額度用完（agy 429）。
  Codex（Zook Waifdance，gpt-6.3-astra，medium，約 19k token）：已修依上一版確認的契約在改休息分鐘後被判失效（v4 用的是當下休息值）、報名同意上一版後改休息不能自動生效、列表在超時分鐘為 NULL 時被當 0 隱藏、門檻說明文字改寫成完整分鐘；補測試 63m（改休息仍有效、改地點失效）、63j 報名後改休息。
  Sonnet 子代理：同樣找到改休息分鐘讓上一版契約失效（已修）；已修簽到不到 30 分鐘又在門檻內簽退時少了重複掃碼確認（63d2）；63j 改用 left() 比對。不改：門檻不存進出勤紀錄（只影響標記與提示、不影響計薪，調低門檻後門檻內舊紀錄沒有核准按鈕，要核准可先改下班時間）。
  測試：正式庫回滾試跑 migration＋第 40、43、56、62、63 組 PASS（修正前後各一次）。手機版面自動檢查本機沒有 chrome-headless-shell（快取被清），一般 Chrome 最小寬度 500 無法量測；新增欄位在會換行的 .row 內、寬 120px。
  上線（2026-12-14）：套用 migration ot_grace，11 個函式與 functions.sql 一致、新函式不開放 anon；GitHub Pages 已提供新版（出勤設定有加班門檻、devlog 有 v1.70）。另查：正式庫 195 份已確認契約中有 21 份（12/11、12/12 兩場已結束的活動）的雜湊對不上任何版本，用改版前規則也是 21 份，非本次造成；下次這兩場活動有觸發重查時會失效，待 Sean 決定是否追查。
- 2026-12-15 v1.71 加班門檻補強（排班通同步 v1.70 時審查發現，舊系統同樣有）：admin_set_attendance 已核准的超時改短到門檻內、仍晚於表定下班就保留核准照實際算；trg_event_terms_changed 不再比對 default_break_minutes（改休息不重查契約，避免 v1–v3 舊模板確認的契約失效）；payroll_clock 快速簽退提示在已過表定下班且未核准時寫結算到表定下班。migration 20261215_ot_grace_fix（附 rollback）。
  Codex（gpt-6.3-astra，medium）：改短後再改長（仍在門檻內）會清掉核准、不滿一分鐘的超時不保留 → 拿掉「不超過上次分鐘數」上限，改為晚於表定下班就保留；63d3 文字為 NULL 會誤過 → coalesce；63n 補驗 clock_out、ok、改長、改回表定下班。Gemini 額度未恢復未用。
  Sonnet 子代理：同樣找到改短再改長的問題（已修）；快速簽退已核准時提示不對 → 加 ot_approved_at is null；補回滾檔。未修：admin_set_attendance 本來就不更新 out_notice_text（既有行為，只影響列表文字）。
  測試：正式庫回滾試跑 migration＋第 40、43、56、62、63 組 PASS（修正前後各一次）。
  上線（2026-12-15）：套用 migration ot_grace_fix，3 個函式 md5 與 functions.sql 一致。
- 2026-12-16 v1.72 改用排班通，舊系統只能看（Sean 決定今天切換、舊系統保留只能看、之後再轉址）：migration 20261216_moved_freeze（附 rollback）建 system_moved_guard／system_move_freeze／system_move_unfreeze（只有 postgres 能呼叫）。凍結＝public 每張表（sessions、admin_sessions、audit_log 除外）加 before insert/update/delete 與 truncate 觸發器，回 system_moved；people、admins 只准改 failed_logins、locked_until（登入照常，改密碼擋）。凍結時 person_incomplete 回 null（資料不齊的人原本要先補資料才看得到薪資）。web/moved.js：每頁頂端新網址（工讀生帶報名碼到 /staff?c=…，後台與 QR 頁到 /admin），列印不印。測試 supabase/tests/moved_freeze.sql（7 組，回滾）。Gemini 每週額度 0%。
  Codex（Zook Waifdance，gpt-6.3-astra，medium，約 46k token）：高 3（提示早於鎖住搬家會讓新系統收到的資料被最後一次搬家蓋掉 → 改順序：凍結、搬、鎖之後才上線提示；資料不齊的人看不到舊薪資 → 已修，補 2f、2g；只裝排程不會寄 Email → 舊系統 Email 通知本來就關閉，切換只接 LINE）、中 4（舊證件上傳會先上傳檔案再寫表被擋，留下孤兒檔：不修，量小、舊系統只能看；排程逐家跑含測試公司：雲端測試公司沒設 LINE／Email，不會寄；跨 18:00 漏提醒、LINE 設好前累積提醒：排程等 LINE 設好才裝，必要時只對 WORKS 補排）、低 3（測試漏 authenticated 對 guard：已補；QR 頁提示在置中區塊內：不改，看得到；排程只有靜態檢查：切換後雲端核對 cron.job）。
  Sonnet 子代理：同樣找到資料不齊看不到薪資（已修）；提示會印進薪資單（已修）；service_role 能解除凍結（已撤權並補測試）；沒開通過密碼的人不能在舊系統開通（不改：到排班通開通）；寫入被擋只顯示連線失敗（不改：頂端已有說明）；凍結要逐表拿鎖（套用時 lock_timeout 5 秒）；建議先停舊 LINE 排程再凍結（照做）。
  測試：凍結測試修正前 FAIL [2f][2g][6]，修正後 PASS。整份 regression 另有 39q、62a–c 失敗，與本次無關（未凍結時新函式都不生效；62 組之前就記載同敘述讀到舊值的問題），未處理。
  上線（2026-12-16）：停用 line-notify-tick、line-reminders（active=false）→ 套 migration → system_move_freeze() 凍結 34 張表，實際試寫回 system_moved → 排班通最後一次搬家與核對 → 鎖住 → 推網站提示。
