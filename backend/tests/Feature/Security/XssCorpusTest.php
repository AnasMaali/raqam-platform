<?php

use App\Content\BodyRenderer;
use App\Content\BodySanitizer;
use App\Content\PostPreview;
use App\Mail\EmailBodySanitizer;
use App\Mail\EmailTemplates;
use App\Mail\TemplateRenderer;
use App\Models\Post;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\Client\Factory;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;

uses(RefreshDatabase::class);

/**
 * What a filter-evasion list tries (scripts, handlers, javascript: in its disguises, SVG and MathML, a frame's srcdoc,
 * markup that changes meaning when parsed again), the bidirectional override and Arabic text around each. Every one
 * sets window.__xN if it ever runs: the site's browser checks look for those names.
 */
const XSS_CORPUS = [
    '<script>window.__x1=1</script>',
    '"><img src=x onerror="window.__x2=1">',
    "'><svg onload=window.__x3=1>",
    '<svg><script>window.__x4=1</script></svg>',
    '<math><mtext><table><mglyph><style><img src=x onerror=window.__x5=1>',
    '<a href="javascript:window.__x6=1">رابط</a>',
    '<a href="jav&#x09;ascript:window.__x7=1">رابط</a>',
    '<iframe srcdoc="<script>parent.__x8=1</script>"></iframe>',
    '<details open ontoggle=window.__x9=1>',
    '<svg><foreignObject><img src=x onerror=window.__x10=1></foreignObject></svg>',
    '{{constructor.constructor("window.__x11=1")()}}',
    '</script><script>window.__x12=1</script>',
    "خبر عاجل \u{202E}<img src=x onerror=window.__x13=1>\u{202C} نهاية",
    'سعر الدولار <b onmouseover=window.__x14=1>3.7</b>',
    '<style>@import "https://evil.example/x.css";</style>',
    '<object data="javascript:window.__x16=1"></object>',
    '<form action="javascript:window.__x17=1"><button>زر</button></form>',
    '"><input autofocus onfocus=window.__x18=1>',
    '<img src="x" onerror="window.__x19=1" alt="صورة">',
    '%3Cscript%3Ewindow.__x20=1%3C/script%3E',
    '&lt;script&gt;window.__x21=1&lt;/script&gt;',
    '<base href="https://evil.example/">',
    '<meta http-equiv="refresh" content="0;url=https://evil.example/">',
    '<noscript><p title="</noscript><img src=x onerror=window.__x24=1>">',
    '<x onclick=window.__x25=1>انقر</x>',
    'javascript:window.__x26=1',
    '"});window.__x27=1;//',
    '</title><script>window.__x28=1</script>',
    ']]><script>window.__x29=1</script>',
    "\0<script>window.__x30=1</script>",
    '<a href="&#106;&#97;&#118;&#97;&#115;&#99;&#114;&#105;&#112;&#116;&#58;window.__x31=1">رابط</a>',
    '<a href=" javascript:window.__x32=1">رابط</a>',
    '<a href="data:text/html;base64,PHNjcmlwdD53aW5kb3cuX194MzM9MTwvc2NyaXB0Pg==">رابط</a>',
    '<a href="vbscript:msgbox(34)">رابط</a>',
    '<p style="background:url(javascript:window.__x35=1)">نص</p>',
    '<table background="javascript:window.__x36=1"><tr><td>خلية</td></tr></table>',
    '<div data-type="customBlock" data-id="image" data-config=\'{"media_id":"1 onerror=window.__x37=1"}\'></div>',
    '<blockquote cite="javascript:window.__x38=1">اقتباس</blockquote>',
    '<a href="/\\evil.example">رابط</a>',
    '<svg><animate onbegin=window.__x40=1 attributeName=x dur=1s>',
    '<a href="/news" onclick="window.__x41=1">رابط</a>',
    '<a onmouseover=window.__x42=1 href="https://raqam.ps/">رابط</a>',
    '<p onclick="window.__x43=1">فقرة</p>',
];

/** What in a piece of HTML could run or take the page somewhere: elements, handlers, script addresses. @return list<string> */
function xssProblems(string $html): array
{
    $document = new DOMDocument('1.0', 'UTF-8');
    $previous = libxml_use_internal_errors(true);
    $document->loadHTML('<?xml encoding="UTF-8"><body>'.$html.'</body>', LIBXML_HTML_NOIMPLIED | LIBXML_HTML_NODEFDTD);
    libxml_clear_errors();
    libxml_use_internal_errors($previous);
    $problems = [];
    foreach ((new DOMXPath($document))->query('//*') as $element) {
        $tag = strtolower($element->nodeName);
        if (in_array($tag, ['script', 'iframe', 'frame', 'frameset', 'object', 'embed', 'applet', 'base', 'meta', 'link', 'style', 'form', 'input',
            'button', 'textarea', 'select', 'svg', 'math', 'template', 'noscript', 'xmp', 'plaintext', 'title', 'foreignobject', 'animate', 'set', 'x'], true)) {
            $problems[] = "<{$tag}>";
        }
        foreach ($element->attributes as $attribute) {
            $name = strtolower($attribute->name);
            $value = strtolower((string) preg_replace('/[\x00-\x20\x7f]+/', '', html_entity_decode($attribute->value, ENT_QUOTES | ENT_HTML5)));
            if (str_starts_with($name, 'on') || in_array($name, ['srcdoc', 'formaction', 'xmlns', 'xlink:href', 'autofocus', 'background'], true)) {
                $problems[] = "{$tag}@{$name}";
            }
            // The only styles the platform writes itself: a picture's focal point, a mail's link colour and code box.
            if ($name === 'style' && preg_match('/^(object-position:[\d.]+% [\d.]+%|color:#[0-9a-f]{6}|display:inline-block;font-size:32px;letter-spacing:8px;font-weight:bold)$/', $attribute->value) !== 1) {
                $problems[] = "{$tag}@style={$attribute->value}";
            }
            if (in_array($name, ['href', 'src', 'srcset', 'action', 'poster', 'data', 'cite', 'lowsrc'], true)
                && (preg_match('/^(javascript|vbscript|livescript|data):/', $value) === 1 || preg_match('~^/[/\\\\]~', $value) === 1)) {
                $problems[] = "{$tag}@{$name}={$value}";
            }
        }
    }

    return $problems;
}

/** The text cell of a system e-mail: what the template and its values make, without the frame around it. */
function xssMailText(string $html): string
{
    $document = new DOMDocument('1.0', 'UTF-8');
    $previous = libxml_use_internal_errors(true);
    $document->loadHTML('<?xml encoding="UTF-8">'.$html);
    libxml_clear_errors();
    libxml_use_internal_errors($previous);
    $cell = (new DOMXPath($document))->query('//td[@dir="rtl"]')->item(0);
    expect($cell)->not->toBeNull();
    $inner = '';
    foreach ($cell->childNodes as $node) {
        $inner .= $document->saveHTML($node);
    }

    return $inner;
}

/** The ways a payload reaches an article body: as it is, inside a paragraph, inside a link or its title, next to Arabic. @return array<string, string> */
function xssWrappings(string $payload): array
{
    $attribute = htmlspecialchars($payload, ENT_QUOTES);

    return [
        'as typed' => $payload, 'in a paragraph' => "<p>{$payload}</p>", 'as a link' => "<a href=\"{$payload}\">رابط</a>",
        'as a link escaped' => "<a href=\"{$attribute}\">رابط</a>", 'as a title' => "<a href=\"/news\" title=\"{$payload}\">رابط</a>",
        'between Arabic words' => "<p>قال الوزير {$payload} أمس</p>", 'in a table' => "<table><tr><td>{$payload}</td></tr></table>",
    ];
}

test('every payload written into an article body is saved and shown with nothing that runs, and cleaning it again changes nothing', function () {
    $sanitizer = app(BodySanitizer::class);
    $renderer = app(BodyRenderer::class);
    insertMedia(['visibility' => 'public']);
    $found = [];
    foreach (XSS_CORPUS as $i => $payload) {
        foreach (xssWrappings($payload) as $how => $html) {
            $clean = $sanitizer->clean($html);
            $shown = $renderer->html($clean);
            foreach (['saved' => $clean, 'shown' => $shown] as $stage => $out) {
                foreach (xssProblems($out) as $problem) {
                    $found[] = "#{$i} {$how} {$stage}: {$problem}";
                }
            }
            if ($sanitizer->clean($clean) !== $clean) {
                $found[] = "#{$i} {$how}: cleaning the saved text again changed it";
            }
        }
    }

    expect($found)->toBe([]);
});

test('a picture whose caption, alt text and credit are payloads shows them as text', function () {
    $sanitizer = app(BodySanitizer::class);
    $renderer = app(BodyRenderer::class);
    $found = [];
    foreach (XSS_CORPUS as $i => $payload) {
        $text = mb_substr(str_replace("\0", '', $payload), 0, 250);
        $media = insertMedia(['visibility' => 'public', 'alt_text' => $text, 'caption' => $text, 'credit' => $text]);
        $config = htmlspecialchars(json_encode(['media_id' => $media, 'caption' => $text], JSON_UNESCAPED_UNICODE), ENT_QUOTES);
        $shown = $renderer->html($sanitizer->clean("<div data-type=\"customBlock\" data-id=\"image\" data-config=\"{$config}\"></div>"));
        expect($shown)->toContain('<figure');
        foreach (xssProblems($shown) as $problem) {
            $found[] = "#{$i}: {$problem}";
        }
    }

    expect($found)->toBe([]);
});

test('every payload in an e-mail template is cleaned on save, and as a visitor\'s value it is escaped', function () {
    EmailTemplates::install();
    $found = [];
    foreach (XSS_CORPUS as $i => $payload) {
        foreach (xssWrappings($payload) as $how => $html) {
            foreach (xssProblems(EmailBodySanitizer::clean($html)) as $problem) {
                $found[] = "#{$i} {$how}: {$problem}";
            }
        }
        $mail = TemplateRenderer::render('admin_contact_message', ['الاسم' => $payload, 'الموضوع' => $payload, 'الرسالة' => $payload, 'البريد' => $payload, 'الهاتف' => $payload]);
        foreach (xssProblems($mail['html']) as $problem) {
            $found[] = "#{$i} as a value: {$problem}";
        }
        if (str_contains($mail['subject'], "\n") || str_contains($mail['subject'], "\r")) {
            $found[] = "#{$i}: the subject holds a line break";
        }
    }

    expect($found)->toBe([]);
});

test('the panel and the preview show every payload in a title, excerpt, tag and visitor message as text', function () {
    $admin = User::query()->findOrFail(staffAdmin());
    $this->actingAs($admin);
    $marked = array_values(array_filter(XSS_CORPUS, fn ($p) => strpbrk($p, '<>"\'') !== false));
    $found = [];
    foreach ($marked as $i => $payload) {
        $text = str_replace("\0", '', $payload);
        $post = insertPost(['title' => $text, 'excerpt' => $text, 'slug' => 'مادة-'.$i, 'body' => '<p>نص</p>']);
        $tag = DB::table('tags')->insertGetId(['name_ar' => mb_substr($text, 0, 80), 'slug' => 'وسم-'.$i]);
        DB::table('post_tags')->insert(['post_id' => $post, 'tag_id' => $tag]);
        $message = DB::table('contact_messages')->insertGetId(['name' => mb_substr($text, 0, 100), 'email' => 'visitor@example.com', 'subject' => mb_substr($text, 0, 200), 'message' => $text]);

        $pages = [
            'posts list' => route('filament.admin.resources.posts.index', [], false),
            'post edit' => route('filament.admin.resources.posts.edit', ['record' => $post], false),
            'tags list' => route('filament.admin.resources.tags.index', [], false),
            'message' => route('filament.admin.resources.contact-messages.view', ['record' => $message], false),
            'preview' => app(PostPreview::class)->url(Post::query()->findOrFail($post)),
        ];
        foreach ($pages as $page => $url) {
            $answer = $this->get($url);
            if ($answer->status() !== 200) {
                $found[] = "#{$i} {$page}: status {$answer->status()}";

                continue;
            }
            if (str_contains($answer->getContent(), $text)) {
                $found[] = "#{$i} {$page}: the payload is in the page unescaped";
            }
        }
        DB::table('post_tags')->where('post_id', $post)->delete();
        DB::table('posts')->where('id', $post)->delete();
    }

    expect($found)->toBe([]);
});

test('a visitor\'s message made of payloads reaches the admins\' e-mail and the automatic reply as text', function () {
    config(['mail.default' => 'array', 'raqam.api.site_token' => 'xss-site-token', 'raqam.turnstile.secret' => 'turnstile-secret', 'raqam.turnstile.hostnames' => 'raqam.ps']);
    Cache::flush();
    staffAdmin('admin@raqam.example');
    $found = [];
    foreach (XSS_CORPUS as $i => $payload) {
        Http::swap(new Factory);
        Http::fake(['challenges.cloudflare.com/*' => Http::response(['success' => true, 'action' => 'contact', 'hostname' => 'raqam.ps'])]);
        Cache::flush();   // the limits per address and per e-mail are not what is tested here
        $answer = $this->flushHeaders()->withHeaders(['X-Raqam-Site-Token' => 'xss-site-token', 'X-Raqam-Visitor-Ip' => '203.0.113.'.($i + 1), 'User-Agent' => PERSON_AGENT])
            ->postJson('/api/v1/contact', ['name' => mb_substr($payload, 0, 100), 'email' => "v{$i}@example.com", 'phone' => '', 'subject' => mb_substr($payload, 0, 150),
                'message' => "رسالة {$payload}", 'turnstile_token' => 'tok', 'website' => '']);
        if ($answer->status() !== 202) {
            continue;   // refused as a message (a name that is not a name, say): nothing reaches anyone
        }
        foreach ([...sentEmailsTo('admin@raqam.example'), ...sentEmailsTo("v{$i}@example.com")] as $mail) {
            $html = (string) $mail->getHtmlBody();
            // The frame (head, layout table) is ours; what the visitor wrote is in the text cell.
            foreach (xssProblems(xssMailText($html)) as $problem) {
                $found[] = "#{$i}: {$problem}";
            }
            if (strpbrk($payload, '<>') !== false && str_contains($html, mb_substr(str_replace("\0", '', $payload), 0, 100))) {
                $found[] = "#{$i}: the payload is in the message unescaped";
            }
            if (preg_match('/[\r\n]/', $mail->getSubject()) === 1) {
                $found[] = "#{$i}: the subject holds a line break";
            }
        }
    }

    expect($found)->toBe([]);
});
