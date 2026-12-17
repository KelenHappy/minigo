# Mini Go 編譯器報告

學號：112590024

這個專案用 OCaml 實作 Mini Go 到 x86-64 組語的編譯器。lexer、parser、AST 定義、`Rewrite`、組語 DSL 與主程式由課程骨架提供，我們實作了靜態型別檢查（`typing.ml`）與程式碼生成（`compile.ml`），並修正了 `rewrite.ml` 的幾個問題以及 `minigo.ml` 的錯誤訊息格式。

## 1. 建置與執行

```
make                 # 用 dune 建置出 minigo
./minigo [--parse-only | --type-only | --debug] file.go
gcc -no-pie file.s -o file && ./file
```

環境需要 OCaml、dune (>= 3.13) 和 menhir。

- 錯誤輸出：依規格把詞法、語法、型別錯誤印到 stderr，格式為 `file.go:行:欄:`（欄號從 1 開始，跟 Go 一致）接下一行訊息，exit code 為 1；內部錯誤的 exit code 是 2。原本骨架 `minigo.ml` 的 `report_loc` 會印出 OCaml 格式（`File "f.go", line 4, characters 5-6:`），所以有改掉。
- 連結選項：產生的組語使用絕對位址（骨架 `ilab` 會產生 `$label`），在預設開 PIE 的 gcc 需要加 `-no-pie`（規格和測試腳本都有加）。

## 2. 編譯流程

`Lexer` -> `Parser` (`Ast`) -> `Typing.file` (`Tast`) -> `Rewrite.file` (`Tast`) -> `Compile.file` (`X86_64.program`)

## 3. 靜態型別檢查（`typing.ml`）

依規格分為三個 pass：

1. 先註冊所有 struct 名稱並檢查不重複，此時不檢查欄位，讓 struct 和函式可以互相遞迴。
2. 註冊函式簽名與 struct 欄位，檢查函式名、參數名、欄位名不能重複，並確認型別都是 well-formed。
3. 檢查函式主體與全域條件：
   - 用 DFS（記錄 visiting / visited 狀態）檢查有沒有未經過指標的遞迴 struct，同時順便算好各欄位偏移 `f_ofs` 和 struct 總大小 `s_size`（純量欄位佔 8 bytes，巢狀 struct 依自身大小直接展開內嵌）。
   - 檢查是否存在無參數、無回傳值的 `main`。
   - 檢查 `import "fmt"` 與實際使用 `fmt.Print` 是否充要一致（有使用就必須 import，沒使用就不能 import）。

一些實作上的細節與選擇：

- 左值判斷：`type_expr_lval` 除了回傳 `Tast.expr` 也會回傳是否為左值，供賦值、`++`/`--` 和 `&` 檢查。遇到 `&e` 時會把底層變數的 `v_addr` 設成 `true`（若是 `e.f`，只有當 `e` 是 struct 值而非指標時才往下標記），讓後面的 `Rewrite` 把該變數搬到 heap。
- 作用域與變數宣告：`vars` 使用不可變的 map，進入新區塊時沿用外層環境，並另外用 `block_vars` 檢查同一區塊內不允許重複宣告（`_` 例外）。初值表達式會在加入新變數前的環境做型別檢查，所以 `x := x` 會讀到外層的 `x`，與 Go 一致。另外多變數宣告會拆成單變數的 `TEvars`，這樣 `Rewrite` 才能個別決定哪些變數要搬上 heap。
- 未使用變數：在讀取變數時標記 `v_used`，離開區塊時檢查該區塊宣告的所有變數（`_` 除外）是否都有用到。
- 64-bit 整數邊界：lexer 會接受 `9223372036854775808`，型別檢查只允許它直接出現在一元負號 `-` 後面（對應 `Int64.min_int`），單獨出現就報錯。
- 回傳路徑分析：在 parsed AST (`pf_body`) 上實作 Go 的 terminating statement 規則。區塊的最後一個敘述必須是 terminating、`if` 要有 `else` 且兩分支皆為 terminating、無條件的 `for { }` 也算 terminating（Mini Go 沒有 `break`）。因為 parser 會把 `for { }` 轉成 `for true { }`，但 Go 本身會拒絕明寫的 `for true { }`，這裡靠位置區分：parser 補上的 `true` 起始位置跟整個 `for` 相同（從 `for` 關鍵字開始），明寫的條件起始位置一定在後面。比起單純檢查「區塊內有無出現 `return`」，這樣才能正確抓出像 `return 1; x++` 這種 Go 會報 missing return 的情況。

## 4. Rewrite 骨架的修正（`rewrite.ml`）

測試時發現課程提供的 `rewrite.ml` 在多重回傳函式巢狀呼叫的情況下有 bug，像 `fmt.Print(swap(two()))` 或 `return swap(two())` 這種合法程式會產生錯誤的 AST 甚至在執行期 segfault。我們只做了幾處最小幅度的修改：

1. `many` 處理 `f(g(...))` 時，原本遞迴誤寫成 `many rw f el'`，修正為 `many rw g el'`。
2. `g(f(...))` 那條規則原本沒檢查 `g` 是否也回傳多個值，導致漏傳存放 `g` 回傳值的指標參數；現在加上 `not (many_results g)` 的條件，當 `g` 也回傳多值時交給下一條呼叫 `many` 的規則處理。
3. 新增 `return f(g(...))`（兩者皆回傳多值）的規則，先宣告暫存變數接住 `g` 的結果再傳給 `f`。
4. 修正 `g(f(...))` 改寫後區塊的型別：原本被標成 `Tmany []`，改回 `g` 的回傳型別，否則後續 `fmt.Print` 會不知道型別，或像 `g(f()) == "s"` 會變成比指標而不是 `strcmp`。

## 5. 程式碼生成（`compile.ml`）

### 資料表示與 Stack Frame

- `int`、`bool`（0/1）、`string`（指向 `.data` 中以 `\0` 結尾字串的指標）與指標（`nil` 為 0）皆為 64-bit word。經過 `Rewrite` 後所有 struct 都在 heap 上，codegen 中 struct 型別的表達式直接用它的位址代表。
- 不做暫存器配置，運算結果放 `%rax`，中間值暫時 push 到 stack 上。
- 函式參數全部透過 stack 傳遞：呼叫端由左到右計算並依序 push，所以第 `i` 個參數（0-based，共 `n` 個）位在 `16 + 8*(n-1-i)(%rbp)`。這跟規格裡的圖示順序相反，但可以保持 Go 由左到右的引數求值順序。呼叫完由呼叫端用 `addq` 清 stack，回傳值放在 `%rax`（多重回傳已由 `Rewrite` 改成傳入指標）。
- 每個 `TEvars` 宣告的區域變數各佔 8 bytes（`-8(%rbp)`、`-16(%rbp)`...），不同區塊不共用 slot，prologue 用 `subq` 一次開好 16-byte 對齊的空間。
- 所有 Mini Go 函式標籤加上 `_mg_` 前綴避免跟 C 函式衝突，程式進入點 `main` 呼叫 `_mg_main` 後回傳 0。

### 運算式與敘述

- 64-bit 整數常數一律用 `movabsq` 載入；`&&` 和 `||` 採短路求值；字串的 `==`/`!=` 呼叫 `strcmp_` 比較內容。
- 除法與取餘：除數為 0 時跳到執行期錯誤；另外特別處理除數為 `-1` 的情況（商取負號、餘數給 0），因為 x86-64 的 `idivq` 算 `min_int / -1` 會產生 SIGFPE，但 Go 定義這個結果是 `min_int`、餘數為 0。
- `for` 迴圈先跳到條件檢查，把條件放在迴圈底部，每圈只需一次條件跳躍。
- 零值初始化：`var` 宣告初始化為 0 / `false` / `nil`；`string` 則初始化成指向空字串 `""` 的指標（不能放 NULL，否則 `printf` 會印 `(null)`、`strcmp` 會當掉）。`TEnew` 用 `calloc_(1, max(size, 8))` 清零後，再把所有 `string` 欄位（包含巢狀 struct 裡的）設成 `""`；`Rewrite` 替被取址變數產生的 `new` 也共用這段邏輯。
- 左值位址：`compile_addr` 統一把左值位址放進 `%rax`（變數用 `leaq`、`*e` 取指標值、`e.f` 在基底位址加上 `f_ofs`，其中 `e` 若是 `*S` 先解參考、若是 `S` 則遞迴取位址）。賦值、`++`/`--`、`&e` 與欄位/解參考讀值都建立在這個函式上。
- 賦值求值順序（`*e = e'` / `e.f = e'`）：比照 gc 的行為，同一敘述內的函式呼叫會依字面順序先執行，之後才做解參考。當左側不含函式呼叫時先算右側再算左側位址，因此 `p == nil` 時 `p.x = val()` 會先執行完 `val()` 才 panic，而 `p.x = change(&p)` 會寫進更新後的 `p`；當左側含有函式呼叫時先算左側（如 `get(o).a = val()` 先呼叫 `get`）。
- 執行期錯誤：每次解參考前檢查是否為 nil，除法前檢查除數是否為 0。出錯時跳到共用處理程式，透過 `fprintf` 印出與 Go 相同的第一行 panic 訊息到 stderr 後呼叫 `exit(2)`（`exit` 也會 flush 先前印到 stdout 的輸出）。

### `fmt.Print` 與字串常數

- 引數先由左到右求值並 push 到 stack，再逐一印出。相鄰兩個引數只要都不是 `string`，中間就補印一個空白。
- `int` 印十進位、`bool` 印 `true`/`false`、`string` 用 `"%s"` 輸出（避免字串內的 `%` 被當成格式字元）、`nil` 與 nil 指標印 `<nil>`。
- struct 輸出照 Go `%v` 的規則：struct 值印成 `{f1 f2 ...}`（欄位間空一格，巢狀 struct 遞迴展開，空 struct 印 `{}`）；最外層非 nil 的 `*S` 印成 `&{...}`；struct 內部的指標欄位只印 `<nil>` 或位址，不再展開。
- 對於 `fmt.Print(f(...))`（`f` 回傳 2 個以上的值），`Rewrite` 會改寫成 `{ var v1..vn; f(..., &v1..&vn) }`，codegen 先執行該區塊再依序印出暫存變數。
- 所有 C 函式（`malloc`、`calloc`、`printf`、`strcmp`）都經由 `aligned_call_wrapper` 呼叫以確保 16-byte stack 對齊。
- `.data` 的字串常數由 `compile.ml` 自行用八進位 `\ooo` 輸出跳脫字元，不用骨架的 `X86_64.string`。因為 `X86_64.string` 用 OCaml 的 `%S` 會把非 ASCII 位元組寫成十進位 `\ddd`，但 GNU as 會當八進位解析，導致中文等 UTF-8 字串印出亂碼。

## 6. 測試情形

- Part 1（語法）：`./test -1` 154/154 通過。
- Part 2（型別）：`./test -2` 109/109 通過。（`.split` 測資在 `/tmp` 複本解開測試，不動原本的 `tests/`）。
- Part 3（執行）：`./test -3` 的 Compilation、Generated code、Code behavior 皆為 36/36（因 repo 未附 `tests/exec/*.out`，期望輸出是在複本中以 `go run` 產生後進行比對）。`tests/exec-fail` 的 2 個程式皆以 exit code 2 結束；`typing/good` 的 21 個程式也都能編譯執行並與 `go run` 輸出一致。
- 另外自行寫了多組測資與 `go run` / `go tool compile` 比對，涵蓋巢狀 struct、`string` 欄位零值、欄位 `++`/`--`、`&x.f`、雙重指標、struct 輸出格式、多重回傳巢狀組合、`min_int / -1`、UTF-8 字串、`for { }` 回傳分析、賦值求值順序、nil 解參考與除以零 panic，以及型別檢查邊界案例（14 個回傳路徑與 58 個其他規則案例）。

## 7. 已知問題、限制與未完成項目

- struct 傳值、回傳 struct 與 struct 賦值：規格 Sec. 3 說明不會測試，且 `Rewrite` 本身也不支援，因此未實作；codegen 若遇到 struct 賦值會直接報內部錯誤離開。struct 當參數傳入時實際上傳遞的是位址，在被呼叫函式內修改內容會影響呼叫端。
- 非 nil 指標輸出：以 `0x%lx` 印出 heap 位址，實際位址數值會與 `go run` 不同。
- panic 訊息：僅輸出 Go panic 訊息的第一行到 stderr，不輸出 goroutine stack trace（exit code 維持與 Go 相同的 2）。
- 含函式呼叫的左值 panic 時機：當賦值左側含有函式呼叫且後續解參考遇到 nil（例如 `get(o).q.x = val()` 中 `get(o).q` 為 nil），我們的實作會在呼叫 `val()` 前就 panic，而 gc 會在呼叫 `val()` 之後才 panic，這會影響 panic 前印出的內容。
- 規格與 Go 本身的差異（依規格實作）：`:=` 視為 `var` 的語法糖，因此 `_ := 1` 合法、同一區塊內 `x, z := ...` 重複宣告 `x` 會報錯（與 Go 相反）；`<` 等比較只支援 `int`（不支援 `string`）；常數除以零不會在編譯期報錯，而是在執行期 panic。
- 記憶體管理：依規格不釋放 heap 記憶體；每個區域變數固定佔用獨立的 stack slot，離開區塊後不重複利用。
