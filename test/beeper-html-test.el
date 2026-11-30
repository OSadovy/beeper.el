;;; beeper-html-test.el --- Tests for beeper-html  -*- lexical-binding: t; -*-

;;; Commentary:

;; Rendering, plain text, previews and Markdown for every tag on the
;; server's allow-list.  The inputs are invented, shaped like the
;; formatted bodies the server sends.  libxml itself is not tested.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-html)

(defconst beeper-html-test--fixtures
  (expand-file-name "fixtures/html/"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Directory of the HTML fixtures.")

(defun beeper-html-test--fixture (name)
  "Return the contents of the fixture file NAME, without a final newline."
  (with-temp-buffer
    (insert-file-contents (expand-file-name name beeper-html-test--fixtures))
    (string-trim-right (buffer-string) "\n")))

(defun beeper-html-test--plain (html)
  "Render HTML and return the text without properties."
  (substring-no-properties (beeper-html-render html)))

(defun beeper-html-test--at (string text prop)
  "Return property PROP of STRING at the start of TEXT within it."
  (get-text-property (string-search text string) prop string))

(defun beeper-html-test--button-type (string pos)
  "Return the type of the button in STRING at POS."
  (with-temp-buffer
    (insert string)
    (button-type (button-at (1+ pos)))))

(defun beeper-html-test--faces (string text)
  "Return the faces of STRING at the start of TEXT, as a list."
  (let ((face (beeper-html-test--at string text 'face)))
    (if (listp face) face (list face))))

;;;; Text and whitespace

(ert-deftest beeper-html-test-empty ()
  (should (equal (beeper-html-render nil) ""))
  (should (equal (beeper-html-render "") ""))
  (should (equal (beeper-html-to-plain nil) ""))
  (should (equal (beeper-html-preview "") ""))
  (should (equal (beeper-html-to-markdown nil) "")))

(ert-deftest beeper-html-test-plain ()
  (pcase-dolist (`(,html . ,plain)
                 '(;; A message without a formatted body: escaped text, real
                   ;; newlines.  The same rules hold without the parser.
                   ("one\ntwo\n\nfour" . "one\ntwo\n\nfour")
                   ("a  &amp;\tb\nc &lt;d&gt;" . "a & b\nc <d>")
                   ("\n\n  lead and trail  \n\n" . "lead and trail")
                   ("a  b \n  c\n" . "a b\nc")
                   ("&lt;tag&gt; &amp; &quot;q&quot; a&nbsp;b &#x263A;"
                    . "<tag> & \"q\" a\u00a0b \u263a")
                   ("a<br>b<br />c" . "a\nb\nc")
                   ;; A newline after <br> is the same line break, not a
                   ;; second one.
                   ("a<br>\nb<br>\nc" . "a\nb\nc")
                   ("a <br> b" . "a\nb")
                   ("a<br><br>b" . "a\n\nb")
                   ("a<br>\n<br>\nb" . "a\n\nb")
                   ("<br>a<br><br>" . "a")
                   ;; A <br> right after a block only ends the block's line.
                   ("intro<br><ol start=\"1\"><li value=\"1\">x</li></ol><br>after"
                    . "intro\n1. x\nafter")
                   ("<p>one</p>\n<p>two</p>\n" . "one\ntwo")
                   ("<p>one</p>tail<br><br>more" . "one\ntail\n\nmore")
                   ("<div>a</div><div>b <b>c</b></div>" . "a\nb c")
                   ("<p>a<br></p><p>b</p>" . "a\nb")
                   ("E=mc<sup>2</sup>, H<sub>2</sub>O" . "E=mc2, H2O")
                   ("<ul>\n<li>a</li>\n<li>b</li>\n</ul>" . "• a\n• b")
                   ("<ol start=\"3\"><li>a</li><li value=\"7\">b</li><li>c</li></ol>"
                    . "3. a\n7. b\n8. c")
                   ("<ul><li>a<ul><li>b<ol><li>c</li></ol></li></ul></li><li>d</li></ul>"
                    . "• a\n  • b\n    1. c\n• d")
                   ;; Continuation lines line up with the item text.
                   ("<ol><li>one<br>two</li></ol>" . "1. one\n   two")
                   ;; Loose items.
                   ("<ul>\n<li>\n<p>a</p>\n<p>b</p>\n</li>\n</ul>" . "• a\n  b")
                   ("<ul><li>item<blockquote>quoted<br>two</blockquote></li></ul>"
                    . "• item\n  > quoted\n  > two")
                   ("<ul><li><blockquote>q</blockquote></li></ul>" . "• > q")
                   ("<blockquote><ul><li>a<ul><li>b</li></ul></li></ul></blockquote>"
                    . "> • a\n>   • b")
                   ("above<hr>below" . "above\n──────────\nbelow")
                   ("<details><summary>More</summary>hidden <b>part</b></details>"
                    . "More\nhidden part")
                   ("<mx-reply><blockquote><a href=\"https://matrix.to/#/!r/$e\">In reply to</a> old</blockquote></mx-reply>new"
                    . "new")
                   ("<font>kept</font> <marquee>too</marquee>" . "kept too")
                   ("<span>plain</span> span" . "plain span")))
    (should (equal (beeper-html-test--plain html) plain))))

(ert-deftest beeper-html-test-pre ()
  (let ((r (beeper-html-render
            "<p>before</p>\n<pre><code class=\"language-python\">def f():\n    return  1\n\n# end\n</code></pre>\n<p>after</p>")))
    (should (equal (substring-no-properties r)
                   "before\ndef f():\n    return  1\n\n# end\nafter"))
    (should (memq 'beeper-html-code (beeper-html-test--faces r "    return"))))
  ;; A newline right after <pre> is not content.
  (should (equal (beeper-html-test--plain "<pre>\nx\n  y</pre>") "x\n  y"))
  (should (equal (beeper-html-test--plain "<blockquote><pre>a\n\n b</pre></blockquote>")
                 "> a\n>\n>  b")))

;;;; Inline formatting

(ert-deftest beeper-html-test-inline-faces ()
  (dolist (case '(("strong" . beeper-html-bold) ("b" . beeper-html-bold)
                  ("em" . beeper-html-italic) ("i" . beeper-html-italic)
                  ("u" . beeper-html-underline) ("del" . beeper-html-strike)
                  ("s" . beeper-html-strike) ("code" . beeper-html-code)))
    (let ((r (beeper-html-render (format "x <%s>styled</%s> y" (car case) (car case)))))
      (should (equal (substring-no-properties r) "x styled y"))
      (should (equal (beeper-html-test--faces r "styled") (list (cdr case))))
      (should-not (get-text-property 0 'face r)))))

(ert-deftest beeper-html-test-nested-faces ()
  (let ((r (beeper-html-render "<strong>bold <em>both <del>all</del></em></strong>")))
    (should (equal (beeper-html-test--faces r "bold") '(beeper-html-bold)))
    (should (equal (beeper-html-test--faces r "both")
                   '(beeper-html-italic beeper-html-bold)))
    (should (equal (beeper-html-test--faces r "all")
                   '(beeper-html-strike beeper-html-italic beeper-html-bold)))))

(ert-deftest beeper-html-test-headings ()
  (dotimes (i 6)
    (let ((r (beeper-html-render (format "<h%d>Title</h%d>body" (1+ i) (1+ i)))))
      (should (equal (substring-no-properties r) "Title\nbody"))
      (should (memq 'beeper-html-heading (beeper-html-test--faces r "Title")))
      (should-not (get-text-property (string-search "body" r) 'face r)))))

(ert-deftest beeper-html-test-colors ()
  (let ((html "<span data-mx-color=\"#ff0000\" data-mx-bg-color=\"#00ff00\">hot</span>"))
    (let ((faces (beeper-html-test--faces (beeper-html-render html) "hot")))
      (should (member '(:foreground "#ff0000") faces))
      (should (member '(:background "#00ff00") faces)))
    (let ((beeper-html-use-colors nil))
      (should-not (get-text-property 0 'face (beeper-html-render html)))))
  (should-not (get-text-property
               0 'face (beeper-html-render "<span data-mx-color=\"red;x\">t</span>"))))

;;;; Blocks

(ert-deftest beeper-html-test-blockquote ()
  (let ((r (beeper-html-render
            "<blockquote>\n<p>first</p>\n<p>second<br>third</p>\n</blockquote>\n<p>reply</p>")))
    (should (equal (substring-no-properties r) "> first\n> second\n> third\nreply"))
    (should (memq 'beeper-html-quote (beeper-html-test--faces r ">")))
    (should (memq 'beeper-html-quote (beeper-html-test--faces r "first")))
    (should-not (get-text-property (string-search "reply" r) 'face r)))
  (should (equal (beeper-html-test--plain
                  "<blockquote>a<blockquote>b<br>c</blockquote>d</blockquote>")
                 "> a\n> > b\n> > c\n> d"))
  (let ((beeper-html-quote-prefix "| "))
    (should (equal (beeper-html-test--plain "<blockquote>q</blockquote>") "| q"))))

(ert-deftest beeper-html-test-table ()
  (let ((r (beeper-html-render
            (concat "<table>\n<caption>Scores</caption>\n"
                    "<thead><tr><th>name</th><th>pts</th></tr></thead>\n"
                    "<tbody>\n<tr><td>ann</td><td> 3 </td></tr>\n"
                    "<tr><td></td><td>4</td></tr>\n</tbody></table>"))))
    (should (equal (substring-no-properties r)
                   ;; The empty first cell still shows its separator.
                   "Scores\nname | pts\nann | 3\n | 4"))
    (should (memq 'beeper-html-heading (beeper-html-test--faces r "pts")))
    (should-not (get-text-property (string-search "ann" r) 'face r))))

;;;; Links, images, spoilers

(ert-deftest beeper-html-test-link ()
  (let* ((r (beeper-html-render
             "see <a href=\"https://example.org/x\" rel=\"noopener\" target=\"_blank\">the <b>page</b></a>."))
         (pos (string-search "the" r)))
    (should (equal (substring-no-properties r) "see the page."))
    (should (eq (beeper-html-test--button-type r pos) 'beeper-html-link))
    (should (equal (get-text-property pos 'beeper-url r) "https://example.org/x"))
    (should (equal (get-text-property (string-search "page" r) 'beeper-url r)
                   "https://example.org/x"))
    (should (memq 'beeper-html-bold (beeper-html-test--faces r "page")))
    (should (memq 'link (beeper-html-test--faces r "page")))
    ;; Neither the space before nor the period after is part of it.
    (should-not (get-text-property (1- pos) 'beeper-url r))
    (should-not (get-text-property (string-search "." r) 'beeper-url r))
    (with-temp-buffer
      (insert r)
      (let (browsed)
        (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq browsed url))))
          (push-button (1+ pos)))
        (should (equal browsed "https://example.org/x")))))
  (let ((r (beeper-html-render "<a name=\"anchor\">no href</a>")))
    (should (equal r "no href"))
    (should-not (get-text-property 0 'button r))))

(ert-deftest beeper-html-test-image ()
  (let ((r (beeper-html-render
            "hi <img data-mx-emoticon=\"\" src=\"mxc://example.org/abc\" alt=\":wave:\" title=\":wave:\" height=\"32\"> <b>there</b>")))
    (should (equal (substring-no-properties r) "hi :wave: there"))
    (should (equal (beeper-html-test--at r ":wave:" 'beeper-emoji-src)
                   "mxc://example.org/abc")))
  (should (equal (beeper-html-test--plain "<img title=\"t\" src=\"mxc://e/x\">") "t"))
  (should (equal (beeper-html-test--plain "<img src=\"mxc://e/x\">") "[image]"))
  (should (equal (beeper-html-test--plain "<img alt=\"a\"> <img alt=\"b\">") "a b")))

(ert-deftest beeper-html-test-spoiler-render ()
  (let ((r (beeper-html-render
            "a <span data-mx-spoiler=\"\">secret <b>bit</b></span> b <span data-mx-spoiler=\"plot\">twist</span>")))
    (should (equal (substring-no-properties r)
                   "a [spoiler]secret bit b [spoiler: plot]twist"))
    (should (eq (get-text-property (string-search "secret" r) 'invisible r)
                'beeper-spoiler))
    (should (get-text-property (string-search "bit" r) 'beeper-spoiler r))
    (should (memq 'beeper-html-bold (beeper-html-test--faces r "bit")))
    (should-not (get-text-property (string-search " b " r) 'invisible r))
    (should (memq 'beeper-html-spoiler (beeper-html-test--faces r "[spoiler]")))
    (should-not (get-text-property (string-search "[spoiler]" r) 'invisible r)))
  ;; A bare attribute, as Markdown conversion writes it, is a spoiler too.
  (should (equal (beeper-html-test--plain "<span data-mx-spoiler>x</span>")
                 "[spoiler]x")))

(ert-deftest beeper-html-test-spoiler-reveal ()
  (with-temp-buffer
    (insert (beeper-html-render
             "<span data-mx-spoiler=\"\">one</span> and <span data-mx-spoiler=\"\">two</span>"))
    (put-text-property (point-min) (point-max) 'read-only t)
    (goto-char (point-min))
    (push-button)
    (should (equal (buffer-string) "one and [spoiler]two"))
    (should-not (get-text-property (point-min) 'invisible))
    (should (get-text-property (point-min) 'beeper-spoiler))
    (should (eq (get-text-property (- (point-max) 1) 'invisible) 'beeper-spoiler))
    ;; From the hidden text, too.
    (beeper-html-reveal-spoiler (- (point-max) 1))
    (should (equal (buffer-string) "one and two"))
    (should-not (text-property-any (point-min) (point-max) 'invisible 'beeper-spoiler))
    (should-error (beeper-html-reveal-spoiler (point-min)) :type 'user-error)))

;;;; Plain text and previews

(ert-deftest beeper-html-test-to-plain ()
  (let ((p (beeper-html-to-plain
            "<blockquote>q</blockquote><p><a href=\"https://e.org\">l</a> <span data-mx-spoiler=\"\">s</span></p>")))
    (should (equal p "> q\nl s"))
    (should-not (text-properties-at 0 p))
    (should-not (next-property-change 0 p))))

(ert-deftest beeper-html-test-preview ()
  (should (equal (beeper-html-preview
                  "<p>first  line</p>\n<ul><li>a</li><li>b</li></ul><br>\nlast&nbsp;word ")
                 "first line • a • b last word"))
  (should (equal (beeper-html-preview "a <span data-mx-spoiler=\"\">secret</span> b")
                 "a [spoiler] b"))
  (should (equal (beeper-html-preview "\n  just text \n") "just text"))
  (should-not (next-property-change 0 (beeper-html-preview "<b>x</b> y"))))

(ert-deftest beeper-html-test-one-line ()
  "Whitespace runs become one space; text already so is returned itself."
  (dolist (case '(("a\nb" . "a b") ("a  b" . "a b") (" a" . "a") ("a " . "a")
                  ("a\tb\u00a0c" . "a b c") ("\n" . "")))
    (should (equal (beeper-html-one-line (car case)) (cdr case))))
  (let ((text "Already one line"))
    (should (eq (beeper-html-one-line text) text))))

(ert-deftest beeper-html-test-work-buffers ()
  "Rendering makes no buffer each time."
  (beeper-html-preview "<b>warm</b> up")
  (let ((buffers (buffer-list)))
    (should (equal (beeper-html-preview "<p>a <i>b</i></p>") "a b"))
    (should (equal (beeper-html-render "<b>c</b>") "c"))
    (should (equal (buffer-list) buffers))))

;;;; Markdown

(ert-deftest beeper-html-test-markdown ()
  (pcase-dolist (`(,html . ,md)
                 '(("<strong>b</strong> <em>i</em> <del>d</del> <s>s</s> <code>c</code> <b>b2</b> <i>i2</i>"
                    . "**b** _i_ ~~d~~ ~~s~~ `c` **b2** _i2_")
                   ("<strong>bold <em>both</em></strong>" . "**bold _both_**")
                   ;; Edge whitespace goes outside the markers, which would
                   ;; not parse.
                   ("a<strong> b </strong>c" . "a **b** c")
                   ;; Inside a word, `_' does not emphasise.
                   ("un<em>believ</em>able" . "un*believ*able")
                   ("<code>a`b</code> <code>`x</code>" . "``a`b`` `` `x ``")
                   ("<u>under</u> x<sup>2</sup>" . "under x2")
                   ;; Links.
                   ("<a href=\"https://example.org/a_b\">https://example.org/a_b</a>"
                    . "https://example.org/a_b")
                   ("<a href=\"http://example.org\">example.org</a>" . "example.org")
                   ("<a href=\"mailto:a@example.org\">a@example.org</a>"
                    . "a@example.org")
                   ("<a href=\"https://example.org\">the <b>site</b></a>"
                    . "[the **site**](https://example.org)")
                   ("<a href=\"https://e.org/a (b)\">x</a>" . "[x](<https://e.org/a (b)>)")
                   ("<a name=\"n\">plain</a>" . "plain")
                   ;; Images, spoilers, replies and colours.
                   ("<img data-mx-emoticon=\"\" src=\"mxc://e/x\" alt=\":cat:\"> hi"
                    . ":cat: hi")
                   ("a <span data-mx-spoiler=\"\">b c</span> d" . "a ||b c|| d")
                   ("<mx-reply><blockquote>old</blockquote></mx-reply>new" . "new")
                   ("<span data-mx-color=\"#ff0000\">red</span>" . "red")
                   ;; Lines and paragraphs.
                   ("a<br>\nb<br>c" . "a\nb\nc")
                   ("one\ntwo" . "one\ntwo")
                   ("<p>one</p>\n<p>two<br>three</p>" . "one\n\ntwo\nthree")
                   ("<h1>Big</h1><h3>Small <em>x</em></h3>" . "# Big\n\n### Small _x_")
                   ("a<hr>b" . "a\n\n---\n\nb")
                   ("<details><summary>S</summary><p>body</p></details>" . "S\n\nbody")
                   ;; Code blocks.
                   ("<pre><code class=\"language-elisp\">(car x)\n  *y*\n</code></pre>"
                    . "```elisp\n(car x)\n  *y*\n```")
                   ("<pre><code>has ``` fence\n</code></pre>" . "````\nhas ``` fence\n````")
                   ;; Quotes and lists.
                   ("<blockquote>\n<p>q1</p>\n<p>q2</p>\n</blockquote>\n<p>r</p>"
                    . "> q1\n>\n> q2\n\nr")
                   ("<blockquote>a<blockquote>b</blockquote></blockquote>" . "> a\n>\n> > b")
                   ("<ul>\n<li>a</li>\n<li>b<ul><li>c</li></ul></li>\n</ul>"
                    . "- a\n- b\n  - c")
                   ("<ol start=\"3\"><li>a</li><li value=\"9\">b<ol><li>n</li></ol></li></ol>"
                    . "3. a\n9. b\n   1. n")
                   ("<ul><li>item<blockquote>quoted</blockquote></li></ul>"
                    . "- item\n  > quoted")
                   ("<table><caption>Cap</caption><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>1</td><td>x|y</td></tr><tr><td>2</td></tr></tbody></table>"
                    . "Cap\n\n| a | b |\n| --- | --- |\n| 1 | x\\|y |\n| 2 |  |")
                   ;; Plain text is escaped where it would be Markdown.
                   ("2 * 3" . "2 * 3")
                   ("*not bold*" . "\\*not bold\\*")
                   ("snake_case _x_" . "snake_case \\_x\\_")
                   ("`tick`" . "\\`tick\\`")
                   ("[a](b)" . "\\[a](b)")
                   ("~x~ ~/dir" . "\\~x\\~ \\~/dir")
                   ("a||b" . "a\\|\\|b")
                   ("a\\b \\* c\\" . "a\\b \\\\\\* c\\\\")
                   ("&amp;amp;" . "\\&amp;")
                   ("# not heading\n#tag" . "\\# not heading\n#tag")
                   ("&gt; not quote" . "\\> not quote")
                   ("- not item\n+ nor this" . "\\- not item\n\\+ nor this")
                   ("1. not a list\n2) neither" . "1\\. not a list\n2\\) neither")
                   ("title\n===" . "title\n\\===")
                   ("a - b 1. c # d" . "a - b 1. c # d")))
    (should (equal (beeper-html-to-markdown html) md))))

;;;; A larger message

(ert-deftest beeper-html-test-fixture-mixed ()
  (let ((html (beeper-html-test--fixture "mixed.html")))
    (should (equal (beeper-html-to-plain html)
                   (beeper-html-test--fixture "mixed.txt")))
    (should (equal (beeper-html-to-markdown html)
                   (beeper-html-test--fixture "mixed.md")))))

;;; beeper-html-test.el ends here
