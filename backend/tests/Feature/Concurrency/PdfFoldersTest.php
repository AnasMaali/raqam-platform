<?php

use App\Support\OfflinePdf;
use Illuminate\Support\Facades\File;

/*
 * Two PDFs drawn at the same moment on a storage that has never drawn one (a new volume, a fresh checkout): an invoice
 * on the worker and an advertiser's report in the panel. mPDF makes its folders and writes each font's measurements
 * the first time it needs them, without expecting another process to do the same at the same moment: one drawing
 * failed with "mkdir(): File exists", or read a font half written ("Undefined variable $cw"). OfflinePdf draws one
 * PDF at a time on a storage.
 *
 * Real child processes (forked, so each has this application with its error handler), held until the same instant on a
 * new storage folder. They touch no database and end with SIGKILL, so no destructor or shutdown handler runs.
 */
test('twelve PDFs started at the same instant on a new storage all draw, and the fonts\' measurements are kept', function () {
    $storage = storage_path();
    try {
        for ($round = 1; $round <= 3; $round++) {
            $base = sys_get_temp_dir().'/raqam-pdf-folders-'.getmypid().'-'.$round;
            File::deleteDirectory($base);
            mkdir($base.'/framework/cache', 0775, true);
            app()->useStoragePath($base);
            expect(is_dir($base.'/framework/cache/mpdf'))->toBeFalse();

            $at = microtime(true) + 0.5;
            $children = [];
            for ($i = 0; $i < 12; $i++) {
                $file = tempnam(sys_get_temp_dir(), 'raqam-pdf-');
                $pid = pcntl_fork();
                if ($pid === 0) {
                    while (microtime(true) < $at) {
                        usleep(100);
                    }
                    try {
                        $bytes = OfflinePdf::draw(['mode' => 'utf-8', 'directionality' => 'rtl', 'autoScriptToLang' => true, 'autoLangToFont' => true],
                            fn (Mpdf\Mpdf $pdf) => $pdf->WriteHTML('<p>نص <b>عريض</b> <i>Latin</i> 123</p>'));
                        $result = str_starts_with($bytes, '%PDF-') ? 'drawn' : 'not a PDF';
                    } catch (Throwable $e) {
                        $result = $e::class.': '.$e->getMessage();
                    }
                    file_put_contents($file, $result);
                    posix_kill(posix_getpid(), SIGKILL);
                }
                $children[] = [$pid, $file];
            }

            $results = [];
            foreach ($children as [$pid, $file]) {
                pcntl_waitpid($pid, $status);
                $results[] = (string) file_get_contents($file) ?: 'the child died';
                @unlink($file);
            }

            expect($results)->each->toBe('drawn')
                ->and(glob($base.'/framework/cache/mpdf/mpdf/ttfontdata/*.cw.dat'))->not->toBeEmpty();   // mPDF's own folder is mpdf/ under it
            File::deleteDirectory($base);
        }
    } finally {
        app()->useStoragePath($storage);
    }
});
