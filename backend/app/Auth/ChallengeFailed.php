<?php

namespace App\Auth;

use RuntimeException;

/**
 * The sign-in's Turnstile challenge was not passed (missing, refused, or Cloudflare could not be asked). Says nothing about
 * the account: it is decided before the e-mail or the password is looked at.
 */
final class ChallengeFailed extends RuntimeException {}
