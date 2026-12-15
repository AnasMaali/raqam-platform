<?php

namespace App\Support;

use Closure;
use Mpdf\Container\SimpleContainer;
use Mpdf\File\LocalContentLoaderInterface;
use Mpdf\Http\ClientInterface;
use Mpdf\Mpdf;
use Mpdf\PsrHttpMessageShim\Response;
use Psr\Http\Message\RequestInterface;
use RuntimeException;

/**
 * An mPDF document that reads nothing while it is drawn: every image and stylesheet it would fetch, from an address or
 * from a file of the server, comes back empty (its two readers are replaced). What it shows is the HTML it is given
 * and mPDF's own fonts, nothing else.
 *
 * One PDF is drawn at a time on a storage (a lock file beside mPDF's folder). mPDF keeps each font's measurements in
 * files it writes the first time the font is used, one after the other, and a drawing in another process that reads
 * them in between fails ("Undefined variable $cw"); it also makes its folders without expecting another process to
 * make the same one ("File exists"). Both happen when two PDFs are drawn at once on a storage that has drawn none yet
 * (an invoice on the worker and a report in the panel, after a new volume). PDFs are few, so waiting costs nothing.
 */
final class OfflinePdf
{
    /**
     * @param  array<string, mixed>  $config  mPDF settings
     * @param  Closure(Mpdf): void  $build  fills the document
     * @return string the PDF's bytes
     */
    public static function draw(array $config, Closure $build): string
    {
        $cache = storage_path('framework/cache');
        if (! is_dir($cache) && ! @mkdir($cache, 0775, true) && ! is_dir($cache)) {
            throw new RuntimeException('The PDF folder cannot be made.');
        }
        $lock = fopen($cache.'/mpdf.lock', 'c');
        if ($lock === false || ! flock($lock, LOCK_EX)) {
            throw new RuntimeException('The PDF lock cannot be taken.');
        }
        try {
            $pdf = self::make($config, $cache.'/mpdf');
            $build($pdf);

            return $pdf->Output('', 'S');
        } finally {
            flock($lock, LOCK_UN);
            fclose($lock);
        }
    }

    /** @param array<string, mixed> $config mPDF settings */
    private static function make(array $config, string $dir): Mpdf
    {
        is_dir($dir) || mkdir($dir, 0775, true);

        $noAddress = new class implements ClientInterface
        {
            public function sendRequest(RequestInterface $request)
            {
                return new Response(403);
            }
        };
        $noFile = new class implements LocalContentLoaderInterface
        {
            public function load($path)
            {
                return '';
            }
        };

        return new Mpdf($config + ['tempDir' => $dir], new SimpleContainer(['httpClient' => $noAddress, 'localContentLoader' => $noFile]));
    }
}
