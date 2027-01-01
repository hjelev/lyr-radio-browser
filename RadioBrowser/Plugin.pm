package Plugins::RadioBrowser::Plugin;

# ----------------------------------------------------------------------------
# Lyrion Music Server (LMS) - Radio Browser plugin
#
# Browses the community-driven directory at api.radio-browser.info and exposes
# Search / Top Stations / By Tag / By Country menus under the native LMS Radio
# menu. Built on Slim::Plugin::OPMLBased so LMS renders the hierarchy natively.
#
# API etiquette enforced (see Radio Browser docs):
#   * No hardcoded mirror - a server is chosen at init via DNS round-robin on
#     all.api.radio-browser.info, with failover to another one on errors.
#   * Every request carries a descriptive User-Agent header.
#   * Stations are identified only by their stationuuid.
#   * Playback is routed through the /json/url/<uuid> click-tracking endpoint so
#     each play counts toward community popularity metrics.
# ----------------------------------------------------------------------------

use strict;
use warnings;

use base qw(Slim::Plugin::OPMLBased);

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Cache;
use Slim::Utils::Prefs;

use URI::Escape qw(uri_escape_utf8);
use Time::HiRes ();

# JSON decoder. LMS bundles JSON::XS; we keep a single entry point so all
# decoding is wrapped in eval for robust error handling.
use JSON::XS ();

use constant USER_AGENT  => 'lyr-radio-browser/0.4.1 (https://github.com/hjelev/lyr-radio-browser)';
use constant DNS_NAME    => 'all.api.radio-browser.info';
use constant FALLBACK_URL => 'https://all.api.radio-browser.info';
use constant LIST_TTL    => 86400;    # cache tags/countries for 1 day
use constant GEO_TTL     => 604800;   # cache detected country for 7 days
# Defaults for the user-configurable station result cap / cache lifetime
# (overridable via the settings page; see _maxResults / _cacheTTLSecs).
use constant DEFAULT_MAX_RESULTS   => 5000;   # effectively "all"; bounds worst-case size
use constant DEFAULT_TOP_RESULTS   => 100;    # global Most Voted/Most Played chart size
use constant DEFAULT_MAX_TAGS      => 1000;   # popular tags shown in browse list
use constant DEFAULT_CACHE_TTL_MIN => 60;     # cache station result lists for 1 hour
use constant DEFAULT_RECENT_COUNT  => 100;    # stations remembered in Recently Played
use constant DEFAULT_QUALITY       => 'best'; # which bitrate of a station to list
use constant MEDIUM_BITRATE        => 128;    # kbps that 'medium' quality aims for
use constant LOSSLESS_BITRATE      => 1000;   # kbps assumed for FLAC without a listed bitrate
use constant META_TTL              => 2592000;# 30d: uuid->metadata cache for play-time lookup

# Large station lists (tag/search/country) are fetched in chunks rather than one
# big request so a slow/huge result set degrades to partial results instead of
# an all-or-nothing timeout. See _stationsRequestPaged.
use constant STATION_PAGE_SIZE         => 500;  # stations requested per chunk
use constant STATION_FETCH_BUDGET_SECS => 30;   # wall-clock ceiling across all chunks of one fetch
use constant STATION_PAGE_PARALLEL     => 4;    # concurrent page requests (bounded: community API)
use constant STATION_RETRY_LIMIT       => 100;  # smaller retry when the very first chunk fails
use constant UUID_BATCH_SIZE           => 100;  # stations per /json/stations/byuuid?uuids= lookup
use constant URL_MAP_LIMIT             => 50000;# reset the in-memory url->uuid map beyond this size

# IP-geolocation providers, tried in order until one yields a 2-letter country
# code. LMS has no built-in country pref, so we infer it from the server's
# public IP. Each entry maps the provider's JSON fields to code/name (name is
# optional - when absent we derive a display name from the code via
# _countryName). The LMS community service is purpose-built for plugins (no rate
# limit) so it is tried first; the rate-limited third-party APIs remain as
# fallbacks should it ever be unavailable. 'lms' marks the community service:
# only it gets Lyrion's API headers, which can include a persistent server id.
use constant GEO_PROVIDERS => (
	{ url => 'https://api.lms-community.org/geoip/', code => 'country', lms => 1 },
	{ url => 'https://ipapi.co/json/', code => 'country_code', name => 'country_name' },
	{ url => 'https://ipwho.is/',      code => 'country_code', name => 'country'      },
);

# Logger category - configurable under Settings > Advanced > Logging.
my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.radiobrowser',
	defaultLevel => 'ERROR',
	description  => 'PLUGIN_RADIOBROWSER',
});

# Plugin preferences (manual country override; blank = auto-detect).
my $prefs = preferences('plugin.radiobrowser');

my $cache;

# Current API base URL. Chosen at init, moved to another mirror by _nextBaseUrl
# when a request fails.
my $BASE_URL = FALLBACK_URL;

# Base URLs of all mirrors found via DNS, in the (random) order we try them.
my @MIRRORS;

# Stream url -> station uuid for every station listed since startup. In memory
# because it is filled for whole lists at once (see _stationsToOpml); entries are
# persisted to the cache only when a station is played.
my %URL_UUID;

# True while a background countries fetch is running.
my $countriesPending = 0;

# ----------------------------------------------------------------------------
# Plugin lifecycle
# ----------------------------------------------------------------------------

sub initPlugin {
	my $class = shift;

	$cache = Slim::Utils::Cache->new();

	$prefs->init({
		countryOverride => '',
		maxResults      => DEFAULT_MAX_RESULTS,
		topResults      => DEFAULT_TOP_RESULTS,
		maxTags         => DEFAULT_MAX_TAGS,
		cacheTTL        => DEFAULT_CACHE_TTL_MIN,
		hideBroken      => 1,
		quality         => DEFAULT_QUALITY,
		recentCount     => DEFAULT_RECENT_COUNT,
		menuLocation    => 'radios',
		recent          => [],
	});

	# Keep the numeric prefs sane: positive integers within practical bounds.
	$prefs->setValidate({ validator => 'intlimit', low => 1, high => 100000 }, 'maxResults');
	$prefs->setValidate({ validator => 'intlimit', low => 1, high => 10000  }, 'topResults');
	$prefs->setValidate({ validator => 'intlimit', low => 1, high => 10000  }, 'maxTags');
	$prefs->setValidate({ validator => 'intlimit', low => 1, high => 10080  }, 'cacheTTL');
	$prefs->setValidate({ validator => 'intlimit', low => 1, high => 1000   }, 'recentCount');

	# Observe playlist commands so each play is captured for the Recently Played
	# list. This is a passive observer (it never modifies playback), and it is
	# guarded so a failure here can never abort initPlugin.
	eval {
		require Slim::Control::Request;
		Slim::Control::Request::subscribe(
			\&_onPlaylistCmd,
			[ ['playlist'], ['play', 'load', 'add', 'insert'] ],
		);
	};
	$log->error("Radio Browser: could not subscribe to playlist commands: $@") if $@;

	# Pick an API mirror via DNS round-robin. Fire-and-forget and fully
	# non-blocking: $BASE_URL stays at FALLBACK_URL (a working round-robin
	# endpoint) until the async resolution lands and updates it.
	_resolveBaseUrlAsync();

	# Web settings page for the manual country override (web UI only).
	if ( main::WEBUI ) {
		require Plugins::RadioBrowser::Settings;
		Plugins::RadioBrowser::Settings->new;
	}

	# Auto-detect the listener's country in the background (unless overridden).
	_maybeDetectCountry();

	# Menu placement (Radio vs Apps) is settings-configurable but only read once
	# here at init, so a change takes effect on the next server restart.
	my $under_apps = _menuLocation() eq 'apps';

	$class->SUPER::initPlugin(
		feed   => \&handleFeed,
		tag    => 'radiobrowser',
		menu   => $under_apps ? 'apps' : 'radios',
		is_app => $under_apps ? 1 : 0,
		weight => 50,
	);
}

sub getDisplayName { 'PLUGIN_RADIOBROWSER' }

# ----------------------------------------------------------------------------
# DNS load balancing (CLAUDE.md sec 3.1) with graceful fallback.
#
# Asynchronously resolve A records for all.api.radio-browser.info, reverse-resolve
# each to a real mirror hostname (e.g. de1.api.radio-browser.info), shuffle them
# and point $BASE_URL at the first. The others are kept for failover (_apiGet).
#
# This MUST stay non-blocking: LMS runs a single-threaded event loop, so a
# synchronous DNS lookup at init could stall the whole server (and playback) for
# seconds (see issue #3). We use AnyEvent::DNS - the same async resolver LMS uses
# internally via Slim::Networking::Async::DNS - which schedules its own timeouts
# and retries on the event loop. The LMS wrapper itself is not usable here: it
# does forward A-resolution only, returns a single address, and has no PTR,
# whereas we need the full A-record list (to randomize) plus a reverse lookup.
#
# Until resolution lands $BASE_URL stays at FALLBACK_URL, which is a fully
# working round-robin endpoint (the wildcard TLS cert covers both it and the
# specific mirrors, so the PTR step is for honoring the per-mirror API guidance,
# not for cert validity). Any failure simply leaves FALLBACK_URL in place.
# ----------------------------------------------------------------------------

sub _resolveBaseUrlAsync {
	my $ok = eval {
		require AnyEvent::DNS;

		AnyEvent::DNS::a( DNS_NAME, sub {
			my @ips = @_;
			unless ( @ips ) {
				$log->warn( 'DNS round-robin: no A records for ' . DNS_NAME . "; keeping $BASE_URL" );
				return;
			}

			my $pending = scalar @ips;
			my %seen;

			for my $ip ( @ips ) {
				# Reverse-resolve so the HTTPS Host header / TLS SNI is a real mirror name.
				AnyEvent::DNS::reverse_lookup( $ip, sub {
					my ( $host ) = @_;
					$host = lc( defined $host ? $host : '' );
					$host =~ s/\.$//;

					# Only accept real mirror names: a generic hosting PTR would
					# fail TLS validation on every request.
					if ( $host =~ /^[a-z0-9-]+\.api\.radio-browser\.info$/ ) {
						$seen{$host} = 1;
					}
					else {
						$log->warn( "DNS round-robin: ignoring $ip, PTR is not a mirror name: '$host'" );
					}

					return if --$pending;
					_setMirrors( keys %seen );
				} );
			}
		} );

		1;
	};

	if ( !$ok ) {
		$log->warn( 'DNS round-robin unavailable (' . ( $@ || 'unknown' ) . "); keeping $BASE_URL" );
	}
}

# Store the usable mirrors in random order, which spreads load across them per
# the API guidelines, and switch to the first one.
sub _setMirrors {
	my @hosts = @_;

	unless ( @hosts ) {
		$log->warn("DNS round-robin: no usable mirrors; keeping $BASE_URL");
		return;
	}

	@MIRRORS = ();
	splice( @MIRRORS, int( rand( @MIRRORS + 1 ) ), 0, "https://$_" ) for @hosts;

	$BASE_URL = $MIRRORS[0];
	$log->info("Radio Browser using base URL: $BASE_URL");
}

# Return the base URL to retry on after $failed failed, or undef when there is
# no alternative. Moves $BASE_URL on, unless a concurrent request already did.
sub _nextBaseUrl {
	my $failed = shift;

	if ( $BASE_URL eq $failed ) {
		@MIRRORS = ( ( grep { $_ ne $failed } @MIRRORS ), ( grep { $_ eq $failed } @MIRRORS ) );

		my ($next) = grep { $_ ne $failed } @MIRRORS, FALLBACK_URL;
		return undef unless $next;

		$BASE_URL = $next;
		$log->warn("Radio Browser: $failed failed, switching to $BASE_URL");
	}

	return $BASE_URL;
}

# ----------------------------------------------------------------------------
# Central async fetch helper. Performs a non-blocking GET against the chosen
# mirror, decodes JSON safely, and routes results to $cb / errors to $ecb.
# A connection failure or server error is retried once on another mirror.
# ----------------------------------------------------------------------------

sub _apiGet {
	my ( $path, $cb, $ecb, $isRetry ) = @_;

	my $base = $BASE_URL;
	my $url  = $base . $path;
	$log->debug("GET $url");

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $data = eval { JSON::XS::decode_json( $http->content ) };

			if ( $@ || !defined $data ) {
				$log->error("JSON decode failed for $url: " . ( $@ || 'empty' ));
				return $ecb->("decode error");
			}

			$cb->($data);
		},
		sub {
			my ( $http, $error, $response ) = @_;
			$log->error("HTTP request failed for $url: " . ( $error || 'unknown' ));

			# A 4xx is about the request, not the mirror: don't fail over.
			my $code = ( $response && $response->code ) || 0;
			if ( !$isRetry && !( $code >= 400 && $code < 500 ) && _nextBaseUrl($base) ) {
				return _apiGet( $path, $cb, $ecb, 1 );
			}

			$ecb->( $error || 'http error' );
		},
		{
			timeout => 15,
		},
	)->get( $url, 'User-Agent' => USER_AGENT );
}

# Build a single OPML error item so menus degrade gracefully instead of hanging.
sub _errorItems {
	return {
		items => [ { name => cstring( undef, 'PLUGIN_RADIOBROWSER_ERROR' ), type => 'text' } ],
	};
}

# ----------------------------------------------------------------------------
# Top-level menu
# ----------------------------------------------------------------------------

sub handleFeed {
	my ( $client, $cb, $args ) = @_;

	# Resolve the listener's country (manual override or auto-detected). If it
	# isn't known yet, trigger detection so a later menu open can show it.
	my ( $code, $name ) = _activeCountry();
	if ($code) {
		_maybeFetchCountryNames($code);
	}
	else {
		_maybeDetectCountry();
	}

	# Top Stations: the global lists, plus country-specific ones when known.
	my @top = (
		{
			name => cstring( $client, 'PLUGIN_RADIOBROWSER_TOP_VOTED' ),
			type => 'link',
			url  => \&topStations,
			passthrough => [ { order => 'topvote' } ],
		},
		{
			name => cstring( $client, 'PLUGIN_RADIOBROWSER_TOP_CLICKED' ),
			type => 'link',
			url  => \&topStations,
			passthrough => [ { order => 'topclick' } ],
		},
	);

	if ( $code ) {
		push @top,
			{
				name => cstring( $client, 'PLUGIN_RADIOBROWSER_TOP_VOTED' ) . " \x{00B7} $name",
				type => 'link',
				url  => \&stationsByCountry,
				passthrough => [ { code => $code, order => 'votes' } ],
			},
			{
				name => cstring( $client, 'PLUGIN_RADIOBROWSER_TOP_CLICKED' ) . " \x{00B7} $name",
				type => 'link',
				url  => \&stationsByCountry,
				passthrough => [ { code => $code, order => 'clickcount' } ],
			};
	}

	my @items = (
		{
			name  => cstring( $client, 'PLUGIN_RADIOBROWSER_SEARCH' ),
			type  => 'search',
			url   => \&searchStations,
		},
		{
			name  => cstring( $client, 'PLUGIN_RADIOBROWSER_TOP' ),
			type  => 'link',
			items => \@top,
		},
		{
			name  => cstring( $client, 'PLUGIN_RADIOBROWSER_BY_TAG' ),
			type  => 'link',
			url   => \&listTags,
		},
		{
			name  => cstring( $client, 'PLUGIN_RADIOBROWSER_BY_COUNTRY' ),
			type  => 'link',
			url   => \&listCountries,
		},
	);

	# Recently Played: locally remembered history, surfaced near the top.
	unshift @items, {
		name => cstring( $client, 'PLUGIN_RADIOBROWSER_RECENT' ),
		type => 'link',
		url  => \&recentStations,
	};

	# Surface local stations prominently as the very first entry.
	if ( $code ) {
		unshift @items, {
			name  => cstring( $client, 'PLUGIN_RADIOBROWSER_LOCAL' ) . " \x{00B7} $name",
			type  => 'link',
			url   => \&stationsByCountry,
			passthrough => [ { code => $code, order => 'votes' } ],
		};
	}

	$cb->({ items => \@items });
}

# ----------------------------------------------------------------------------
# Search by station name. OPML supplies the typed query in $args->{search}.
# ----------------------------------------------------------------------------

sub searchStations {
	my ( $client, $cb, $args ) = @_;

	my $query = $args->{search} || '';
	$query =~ s/^\s+|\s+$//g;

	return $cb->( { items => [ { name => cstring( $client, 'PLUGIN_RADIOBROWSER_NONE' ), type => 'text' } ] } )
		unless length $query;

	my $basePath    = '/json/stations/byname/' . _uri( $query );
	my $querySuffix = 'order=name&reverse=false' . _brokenSuffix();

	_stationsRequestPaged( $client, $cb, $basePath, $querySuffix );
}

# ----------------------------------------------------------------------------
# Top stations (most voted or most clicked).
# ----------------------------------------------------------------------------

sub topStations {
	my ( $client, $cb, $args, $pt ) = @_;

	my $order = ( $pt && $pt->{order} ) || 'topvote';
	my $path  = "/json/stations/$order/" . _topResults();
	$path .= '?hidebroken=true' if _hideBroken();

	_stationsRequest( $client, $cb, $path );
}

# ----------------------------------------------------------------------------
# Tag / genre list -> drill into stations for the chosen tag.
# ----------------------------------------------------------------------------

sub listTags {
	my ( $client, $cb, $args ) = @_;

	my $search_item = {
		name => cstring( $client, 'PLUGIN_RADIOBROWSER_SEARCH_TAGS' ),
		type => 'search',
		url  => \&searchTags,
	};

	# Cache key encodes the limit and hideBroken (which changes the station
	# counts) so a settings change yields a fresh fetch.
	my $cache_key = 'radiobrowser_tags:' . _maxTags() . _brokenSuffix();
	my $cached    = $cache->get($cache_key);
	if ( $cached ) {
		my $items = _tagItems( $client, $cached );
		return $cb->( { items => [ $search_item, @$items ] } );
	}

	_apiGet(
		'/json/tags?order=stationcount&reverse=true&limit=' . _maxTags() . _brokenSuffix(),
		sub {
			my $tags = shift;
			$cache->set( $cache_key, $tags, LIST_TTL );
			my $items = _tagItems( $client, $tags );
			$cb->( { items => [ $search_item, @$items ] } );
		},
		sub { $cb->( _errorItems() ) },
	);
}

sub searchTags {
	my ( $client, $cb, $args ) = @_;

	my $query = $args->{search} || '';
	$query =~ s/^\s+|\s+$//g;

	return $cb->( { items => [ { name => cstring( $client, 'PLUGIN_RADIOBROWSER_NONE' ), type => 'text' } ] } )
		unless length $query;

	_apiGet(
		'/json/tags/' . _uri($query) . '?order=stationcount&reverse=true&limit=100',
		sub {
			my $tags = shift;
			$cb->( { items => _tagItems( $client, $tags ) } );
		},
		sub { $cb->( _errorItems() ) },
	);
}

sub _tagItems {
	my ( $client, $tags ) = @_;

	my @items =
		map {
			{
				name        => ucfirst( $_->{name} ) . ' (' . ( $_->{stationcount} || 0 ) . ')',
				type        => 'link',
				url         => \&stationsByTag,
				passthrough => [ { tag => $_->{name}, count => $_->{stationcount} } ],
			}
		}
		grep { $_->{name} && ( $_->{stationcount} || 0 ) > 0 }
		@{ $tags || [] };

	return @items ? \@items : [ { name => cstring( $client, 'PLUGIN_RADIOBROWSER_NONE' ), type => 'text' } ];
}

sub stationsByTag {
	my ( $client, $cb, $args, $pt ) = @_;

	my $tag         = ( $pt && $pt->{tag} ) || '';
	my $basePath    = '/json/stations/bytagexact/' . _uri( $tag );
	my $querySuffix = 'order=name&reverse=false' . _brokenSuffix();

	_stationsRequestPaged( $client, $cb, $basePath, $querySuffix, $pt && $pt->{count} );
}

# ----------------------------------------------------------------------------
# Country list -> drill into stations for the chosen country code.
# ----------------------------------------------------------------------------

sub listCountries {
	my ( $client, $cb, $args ) = @_;

	my $cached = $cache->get( _countriesKey() );
	return $cb->( { items => _countryItems( $client, $cached ) } ) if $cached;

	_fetchCountries(
		sub { $cb->( { items => _countryItems( $client, shift ) } ) },
		sub { $cb->( _errorItems() ) },
	);
}

# Station counts depend on hideBroken, so each setting has its own cached list.
sub _countriesKey { 'radiobrowser_countries' . _brokenSuffix() }

# Fetch and cache the countries list, plus a longer-lived code -> name map so
# menu titles keep the full country name after the list itself has expired.
sub _fetchCountries {
	my ( $cb, $ecb ) = @_;

	my $key = _countriesKey();

	_apiGet(
		'/json/countries?order=name' . _brokenSuffix(),
		sub {
			my $countries = shift;
			return $ecb->('unexpected response') unless ref $countries eq 'ARRAY';

			$cache->set( $key, $countries, LIST_TTL );

			my %names = map { uc( $_->{iso_3166_1} ) => $_->{name} }
				grep { $_->{iso_3166_1} && $_->{name} } @$countries;
			$cache->set( 'radiobrowser_country_names', \%names, META_TTL ) if %names;

			$cb->($countries);
		},
		$ecb,
	);
}

# Load the country names in the background when $code has no known name yet.
sub _maybeFetchCountryNames {
	my $code = shift;
	return if $countriesPending || _countryName($code) ne $code;

	$countriesPending = 1;
	_fetchCountries( sub { $countriesPending = 0 }, sub { $countriesPending = 0 } );
}

sub _countryItems {
	my ( $client, $countries ) = @_;

	my @items =
		map {
			{
				name        => $_->{name} . ' (' . ( $_->{stationcount} || 0 ) . ')',
				type        => 'link',
				url         => \&stationsByCountry,
				passthrough => [ { code => $_->{iso_3166_1}, count => $_->{stationcount} } ],
			}
		}
		grep { $_->{name} && $_->{iso_3166_1} && ( $_->{stationcount} || 0 ) > 0 }
		@{ $countries || [] };

	return @items ? \@items : [ { name => cstring( $client, 'PLUGIN_RADIOBROWSER_NONE' ), type => 'text' } ];
}

sub stationsByCountry {
	my ( $client, $cb, $args, $pt ) = @_;

	my $code  = ( $pt && $pt->{code} )  || '';
	# Order defaults to alphabetical for the plain browse-by-country menu; callers
	# request 'votes' or 'clickcount' explicitly for the popularity-branded charts
	# (Top Voted/Top Clicked/Local · country), which stay sorted descending.
	my $order       = ( $pt && $pt->{order} ) || 'name';
	my $reverse     = ( $order eq 'name' ) ? 'false' : 'true';
	my $basePath    = '/json/stations/bycountrycodeexact/' . _uri( $code );
	my $querySuffix = 'order=' . _uri( $order ) . '&reverse=' . $reverse . _brokenSuffix();

	# The country browse list passes its count through; the Local/Top-by-country
	# entries only carry {code, order}, so fall back to the cached countries list.
	my $count = ( $pt && $pt->{count} ) || _countryStationCount( $code );

	_stationsRequestPaged( $client, $cb, $basePath, $querySuffix, $count );
}

# Look up a country's station count from the cached countries list (undef when
# the list isn't cached yet - callers then fall back to the sequential fetch).
sub _countryStationCount {
	my $code = shift or return undef;

	my $countries = $cache->get( _countriesKey() );
	return undef unless ref $countries eq 'ARRAY';

	for my $c ( @{ $countries } ) {
		return $c->{stationcount} if $c->{iso_3166_1} && $c->{iso_3166_1} eq $code;
	}

	return undef;
}

# ----------------------------------------------------------------------------
# Fetch a station list (cached) and hand it back as a grid feed.
#
# The full result set is cached per query ($path uniquely encodes it) so large
# lists aren't refetched while the user scrolls/pages. We return ALL stations:
# LMS XMLBrowser windows long lists server-side, so the client only receives the
# slice it asks for and gets native scroll / next-page (no "load more" needed).
# ----------------------------------------------------------------------------

sub _stationsRequest {
	my ( $client, $cb, $path ) = @_;

	my $key = 'rb_stations:' . $path;
	if ( my $stations = $cache->get($key) ) {
		return $cb->( _stationsFeed( $client, $stations ) );
	}

	_apiGet(
		$path,
		sub {
			my $stations = shift;
			$cache->set( $key, $stations, _cacheTTLSecs() );
			$cb->( _stationsFeed( $client, $stations ) );
		},
		sub { $cb->( _errorItems() ) },
	);
}

# ----------------------------------------------------------------------------
# Paginated station fetch for potentially huge result sets (tag/search/country).
#
# A single request for thousands of stations can be slow enough to blow the
# per-request timeout in _apiGet, and since that request is fully buffered
# there is nothing partial to recover from it if it does. Instead we fetch in
# STATION_PAGE_SIZE chunks via limit/offset, two strategies:
#
#  - When the caller knows the (approximate) total station count - the tag and
#    country menus display it anyway - all pages are computed up front and
#    fetched concurrently, STATION_PAGE_PARALLEL at a time, then stitched back
#    together in order. Failed pages truncate the list at the first gap so
#    ordering stays contiguous; whatever was retrieved is shown, flagged
#    partial. A lone page-0 failure is retried once when other pages succeeded.
#  - Without a count (search), pages are fetched sequentially, accumulating
#    until end-of-data, the cap, or the STATION_FETCH_BUDGET_SECS budget; a
#    failure mid-way returns what has accumulated (flagged partial), and a
#    failure on the very first chunk is retried once with a smaller
#    STATION_RETRY_LIMIT request before giving up.
#
# Only a complete fetch (end of data or hit the user's cap, no failed pages)
# is cached, so a partial result is retried fresh next time rather than stuck
# for the TTL.
# ----------------------------------------------------------------------------

sub _stationsRequestPaged {
	my ( $client, $cb, $basePath, $querySuffix, $count ) = @_;

	my $cap = _maxResults();
	my $key = 'rb_stations:' . $basePath . '?' . $querySuffix . '&limit=' . $cap;

	if ( my $stations = $cache->get($key) ) {
		return $cb->( _stationsFeed( $client, $stations ) );
	}

	if ( $count && $count > 0 ) {
		return _fetchStationPagesParallel( $client, $cb, $basePath, $querySuffix, $cap, $key, $count );
	}

	_fetchStationPage( $client, $cb, $basePath, $querySuffix, $cap, $key, [], 0, Time::HiRes::time(), 0 );
}

# Parallel path: $count is advisory (the tag/country lists are cached for a
# day), so it only decides how many pages to request up front. Short or empty
# pages mean the data ended early; a full last page means there may be more, and
# _finishParallel carries on sequentially from there.
sub _fetchStationPagesParallel {
	my ( $client, $cb, $basePath, $querySuffix, $cap, $key, $count ) = @_;

	my $total    = $count < $cap ? $count : $cap;
	my $numPages = int( ( $total + STATION_PAGE_SIZE - 1 ) / STATION_PAGE_SIZE );

	return _fetchStationPage( $client, $cb, $basePath, $querySuffix, $cap, $key, [], 0, Time::HiRes::time(), 0 )
		if $numPages < 1;

	$log->info("Parallel station fetch: $numPages pages for $basePath (count=$count, cap=$cap)");

	my $st = {
		client      => $client,
		cb          => $cb,
		basePath    => $basePath,
		querySuffix => $querySuffix,
		key         => $key,
		cap         => $cap,
		numPages    => $numPages,
		nextPage    => 0,
		pending     => 0,
		pages       => [],
		failed      => [],
		retried0    => 0,
		done        => 0,
		startedAt   => Time::HiRes::time(),
	};

	_launchStationPages($st);
}

sub _stationPageRequest {
	my ( $st, $i ) = @_;

	my $offset = $i * STATION_PAGE_SIZE;
	my $limit  = $st->{cap} - $offset;
	$limit = STATION_PAGE_SIZE if $limit > STATION_PAGE_SIZE;

	my $path = $st->{basePath} . '?' . $st->{querySuffix} . '&limit=' . $limit . '&offset=' . $offset;

	_apiGet(
		$path,
		sub {
			my $data = shift;
			if ( ref $data eq 'ARRAY' ) {
				$st->{pages}[$i] = $data;
			}
			else {
				$log->error("Unexpected station response shape for $path");
				$st->{failed}[$i] = 1;
			}
			$st->{pending}--;
			_launchStationPages($st);
		},
		sub {
			my $error = shift;
			$log->warn( "Station page $i (offset=$offset) failed for " . $st->{basePath} . ': ' . ( $error || 'error' ) );
			$st->{failed}[$i] = 1;
			$st->{pending}--;
			_launchStationPages($st);
		},
	);
}

# Drainer: keeps up to STATION_PAGE_PARALLEL requests in flight, then hands
# off to _finishParallel exactly once when everything has settled.
sub _launchStationPages {
	my $st = shift;

	while ( $st->{pending} < STATION_PAGE_PARALLEL && $st->{nextPage} < $st->{numPages} ) {

		if ( ( Time::HiRes::time() - $st->{startedAt} ) >= STATION_FETCH_BUDGET_SECS ) {
			$log->warn( 'Station fetch for ' . $st->{basePath} . ' hit the ' . STATION_FETCH_BUDGET_SECS
				. 's budget; dropping pages ' . $st->{nextPage} . '..' . ( $st->{numPages} - 1 ) );
			$st->{failed}[$_] = 1 for $st->{nextPage} .. $st->{numPages} - 1;
			$st->{nextPage} = $st->{numPages};
			last;
		}

		my $i = $st->{nextPage}++;
		$st->{pending}++;
		_stationPageRequest( $st, $i );
	}

	_finishParallel($st) if $st->{pending} == 0 && $st->{nextPage} >= $st->{numPages};
}

sub _finishParallel {
	my $st = shift;

	# Page 0 failing alone would leave nothing to show even though the API is
	# demonstrably up (other pages made it) - give it one more chance.
	if ( $st->{failed}[0] && !$st->{retried0}
		&& grep { defined $st->{pages}[$_] } 1 .. $st->{numPages} - 1 ) {
		$log->warn( 'Retrying failed first page for ' . $st->{basePath} );
		$st->{retried0}  = 1;
		$st->{failed}[0] = 0;
		$st->{pending}   = 1;
		return _stationPageRequest( $st, 0 );
	}

	return if $st->{done}++;

	# Keep only the contiguous prefix so an alphabetical list has no holes.
	my @stations;
	my $truncated = 0;
	for my $i ( 0 .. $st->{numPages} - 1 ) {
		if ( $st->{failed}[$i] ) {
			$truncated = 1;
			last;
		}
		push @stations, @{ $st->{pages}[$i] || [] };
	}

	my $anyFailed = grep { $_ } @{ $st->{failed} };

	if ( $anyFailed && !@stations ) {
		$log->error( 'Station fetch failed entirely for ' . $st->{basePath} );
		return $st->{cb}->( _errorItems() );
	}

	if ($anyFailed) {
		$log->warn( 'Returning partial result of ' . scalar(@stations) . ' stations for ' . $st->{basePath}
			. ( $truncated ? ' (truncated at first failed page)' : '' ) );
		return $st->{cb}->( _stationsFeed( $st->{client}, \@stations, 1 ) );
	}

	my $fetched = $st->{numPages} * STATION_PAGE_SIZE;
	if ( $fetched < $st->{cap} && @{ $st->{pages}[-1] || [] } >= STATION_PAGE_SIZE ) {
		return _fetchStationPage( $st->{client}, $st->{cb}, $st->{basePath}, $st->{querySuffix},
			$st->{cap}, $st->{key}, \@stations, $fetched, $st->{startedAt}, 0 );
	}

	$cache->set( $st->{key}, \@stations, _cacheTTLSecs() );
	$st->{cb}->( _stationsFeed( $st->{client}, \@stations, 0 ) );
}

# Sequential path (no count known, e.g. search-by-name).
sub _fetchStationPage {
	my ( $client, $cb, $basePath, $querySuffix, $cap, $key, $acc, $offset, $startedAt, $retried ) = @_;

	my $chunkLimit = $cap - $offset;
	$chunkLimit = STATION_PAGE_SIZE if $chunkLimit > STATION_PAGE_SIZE;
	$chunkLimit = STATION_RETRY_LIMIT if $retried && $offset == 0 && STATION_RETRY_LIMIT < $chunkLimit;

	my $path = $basePath . '?' . $querySuffix . '&limit=' . $chunkLimit . '&offset=' . $offset;

	# One-shot rescue when the very first chunk fails: a smaller request has a
	# better chance of beating the per-request timeout, and even 100 stations
	# beats an empty menu. If it fills completely, paging resumes normally.
	my $retryFirstChunk = sub {
		$log->warn("First station chunk failed for $basePath; retrying once with limit=" . STATION_RETRY_LIMIT);
		_fetchStationPage( $client, $cb, $basePath, $querySuffix, $cap, $key, [], 0, $startedAt, 1 );
	};

	_apiGet(
		$path,
		sub {
			my $data = shift;

			unless ( ref $data eq 'ARRAY' ) {
				$log->error("Unexpected station response shape for $path");
				return $cb->( _stationsFeed( $client, $acc, 1 ) ) if @$acc;
				return $retryFirstChunk->() unless $retried;
				return $cb->( _errorItems() );
			}

			push @$acc, @$data;
			my $got = scalar @$data;

			my $complete = $got < $chunkLimit || scalar(@$acc) >= $cap;    # end of data, or hit the cap
			my $overBudget = ( Time::HiRes::time() - $startedAt ) >= STATION_FETCH_BUDGET_SECS;

			if ( $complete || $overBudget ) {
				if ($complete) {
					$cache->set( $key, $acc, _cacheTTLSecs() );
				}
				else {
					$log->warn( "Station fetch for $basePath hit the " . STATION_FETCH_BUDGET_SECS
						. 's budget with ' . scalar(@$acc) . ' stations; returning partial result' );
				}
				return $cb->( _stationsFeed( $client, $acc, $complete ? 0 : 1 ) );
			}

			_fetchStationPage( $client, $cb, $basePath, $querySuffix, $cap, $key, $acc, $offset + $got, $startedAt, $retried );
		},
		sub {
			my $error = shift;
			if ( @$acc ) {
				$log->warn( "Station page fetch failed at offset=$offset for $basePath ("
					. ( $error || 'error' ) . '); returning partial result of ' . scalar(@$acc) . ' stations' );
				return $cb->( _stationsFeed( $client, $acc, 1 ) );
			}
			return $retryFirstChunk->() unless $retried;
			$log->error("Station fetch failed for $path: " . ( $error || 'error' ));
			$cb->( _errorItems() );
		},
	);
}

# ----------------------------------------------------------------------------
# Convert a Radio Browser station array into OPML audio items.
#
# Each station is a directly playable stream. Its url is the station's own
# stream address (url_resolved, falling back to url), used as-is.
#
# We used to point url at Radio Browser's click-tracking playlist endpoint
# /m3u/url/<uuid> instead. That endpoint's M3U always sets #EXTINF:1 (a
# literal 1-second duration, not the standard -1 "unknown/live" convention),
# which LMS took at face value: Now Playing showed a perpetual "0:01 / 0:01"
# and, because the track LMS actually plays is the *resolved inner* stream
# URL rather than our OPML item's URL, the bitrate/line2 metadata below never
# reached the track LMS displays. Streaming directly from the station's own
# URL avoids the M3U hop (and its bogus duration) entirely, and makes the
# metadata below apply to the exact URL LMS plays. The click-count side
# effect of hitting /m3u/url/<uuid> is preserved separately via an explicit
# /json/url/<uuid> ping in _onPlaylistCmd.
#
# We briefly tagged the play url with a '#rb-<uuid>' fragment so the played
# URL LMS reports back could be matched to a station. That broke playback
# entirely: Slim::Player::Protocols::HTTP::new parses the host straight out
# of the full URL string, fragment included, so the appended '#rb-<uuid>'
# corrupted host/port parsing and every stream failed to open ("Couldn't
# create socket binding to  -"). Instead, the stream url is used unmodified
# and the uuid is recovered via the in-memory %URL_UUID map (filled below, read
# in _onPlaylistCmd) keyed on the literal played URL. It must not be a cache
# write: one per station stalls the event loop on slow storage. If two
# stations share the exact same stream url the later one wins that map
# entry - an acceptable edge case next to a plugin that couldn't play any
# station at all.
#
# IMPORTANT: url must be a plain STRING for the item to appear as a playable
# stream. A code reference here would make LMS render the station as a
# browsable folder instead of a track.
#
# Bitrate / codec / country are shown on line2 so the metadata is visible
# without an extra navigation step.
# ----------------------------------------------------------------------------

sub _stationsToOpml {
	my ( $client, $stations ) = @_;

	my @items;

	%URL_UUID = () if keys %URL_UUID > URL_MAP_LIMIT;

	for my $s ( @{ $stations || [] } ) {
		next unless $s->{stationuuid} && $s->{name};
		next if _hideBroken() && defined $s->{lastcheckok} && $s->{lastcheckok} == 0;    # skip broken

		my $stream_url = $s->{url_resolved} || $s->{url};
		next unless $stream_url;    # nothing playable

		my @meta;
		push @meta, $s->{bitrate} . 'k' if $s->{bitrate};
		push @meta, uc $s->{codec}      if $s->{codec};
		push @meta, $s->{countrycode}   if $s->{countrycode};
		my $line2 = join( " \x{00B7} ", @meta );    # space-middot-space separator

		$stream_url =~ s/#.*$//;    # drop any pre-existing fragment; LMS chokes on one (see above)
		$stream_url = _asciiUrl($stream_url);
		$URL_UUID{$stream_url} = $s->{stationuuid};

		push @items, {
			name      => $s->{name},
			line1     => $s->{name},
			line2     => $line2,
			type      => 'audio',
			# Direct, unmodified stream URL. Plays are captured separately via a
			# playlist-command observer that looks the played URL up in the
			# %URL_UUID map set just above (see _onPlaylistCmd).
			url       => $stream_url,
			# Fall back to the plugin's bundled icon so grid tiles aren't blank
			# (and drop malformed favicon values that would render broken).
			image     => ( $s->{favicon} && $s->{favicon} =~ m{^https?://} )
			             ? _asciiUrl( $s->{favicon} )
			             : 'plugins/RadioBrowser/html/images/icon.png',
			# kbps, NOT bps: setRemoteMetadata() multiplies by 1000 itself.
			# Must be non-zero: with no track bitrate, LMS's elapsed-time
			# estimation (StreamingController::playingSongElapsed) gets a
			# byterate of 0 and falls back to "now - remoteStreamStartTime",
			# which renders as a huge epoch-sized elapsed time (~495k hours)
			# on live radio in sync/rebuffer states.
			bitrate   => $s->{bitrate} || 128,
			# No 'playall' here: with it, touch-to-play clients queue the whole
			# list when a single station is tapped.
			on_select => 'play',    # explicit play-on-select hint
		};
	}

	return @items ? \@items : [ { name => cstring( $client, 'PLUGIN_RADIOBROWSER_NONE' ), type => 'text' } ];
}

# ----------------------------------------------------------------------------
# Stream quality
#
# The directory has no notion of one station with several bitrates: each bitrate
# is a separate entry. _pickQuality groups those entries and keeps the one that
# matches the quality setting, at the position of the group's first entry.
#
# Entries belong together when country, homepage host and name (ignoring bitrate
# and codec labels) all match. This is deliberately strict, since a wrong match
# would hide a different station. Entries with an unknown bitrate or a failed
# check are never grouped, so they can't replace a stream known to be good.
#
# Applied when rendering, not before caching, so a settings change takes effect
# at once. Recently Played skips it: it lists exactly what was played.
# ----------------------------------------------------------------------------

sub _pickQuality {
	my $stations = shift || [];

	my %groups;
	my @keys;
	for my $s (@$stations) {
		my $key = _variantKey($s);
		push @keys, $key;
		push @{ $groups{$key} }, $s if defined $key;
	}

	my $quality = _quality();
	my ( @out, %done );
	for my $i ( 0 .. $#keys ) {
		my $key   = $keys[$i];
		my $group = defined $key ? $groups{$key} : [];

		# Entries sharing a single bitrate are not quality variants: keep them all.
		my %rates = map { _bitrateOf($_) => 1 } @$group;
		if ( keys %rates < 2 ) {
			push @out, $stations->[$i];
			next;
		}

		push @out, _bestVariant( $group, $quality ) unless $done{$key}++;
	}

	return \@out;
}

# Choose from a group by bitrate; on a tie the station with more votes wins.
sub _bestVariant {
	my ( $group, $quality ) = @_;

	my ($best) = sort {
		my ( $x, $y ) = ( _bitrateOf($a), _bitrateOf($b) );

		( $quality eq 'low'    ? $x <=> $y
		: $quality eq 'medium' ? ( abs( $x - MEDIUM_BITRATE ) <=> abs( $y - MEDIUM_BITRATE ) || $y <=> $x )
		:                        $y <=> $x )
			|| ( $b->{votes} || 0 ) <=> ( $a->{votes} || 0 )
	} @$group;

	return $best;
}

# Key shared by all bitrates of a station, or undef if it can't be grouped.
sub _variantKey {
	my $s = shift;

	return undef unless $s->{stationuuid} && $s->{name} && ( $s->{url_resolved} || $s->{url} );
	return undef if defined $s->{lastcheckok} && $s->{lastcheckok} == 0;
	return undef unless $s->{countrycode} && _bitrateOf($s);

	my ($host) = ( $s->{homepage} || '' ) =~ m{^\s*https?://(?:www\.)?([^/:?\#\s]+)}i;
	return undef unless $host;

	my $name = lc $s->{name};
	$name =~ s/\b\d{2,4}\s*k(?:b(?:ps|s|it(?:\/s)?)?)?\b/ /g;                # 128k, 128 kbps, 64 kbit/s
	$name =~ s/(?<!\w)(?:mp3|(?:he-?)?aac(?:\+|p|plus)?|ogg|opus|flac)(?!\w)/ /g;    # codec labels
	$name =~ s/[\s\-_|.,:;\/()\[\]]+/ /g;
	$name =~ s/^ | $//g;
	return undef unless length $name;

	return join( "\t", uc $s->{countrycode}, lc $host, $name );
}

# Bitrate in kbps: as listed, else as stated in the station name, else 0.
sub _bitrateOf {
	my $s = shift;

	return $s->{bitrate} if $s->{bitrate};
	return $1 + 0 if ( $s->{name} || '' ) =~ /\b(\d{2,4})\s*k(?:b(?:ps|s|it(?:\/s)?)?)?\b/i;
	return LOSSLESS_BITRATE if uc( $s->{codec} || '' ) eq 'FLAC';
	return 0;
}

# ----------------------------------------------------------------------------
# Wrap a station list in a feed result that asks grid-capable UIs (Material
# skin, controller apps) to render the stations as large artwork tiles instead
# of a one-line text list. menuStyle 'album' + windowStyle 'icon_list' is the
# documented SlimBrowse hint (see slimbrowse.md <window_fields>).
# ----------------------------------------------------------------------------

sub _stationsFeed {
	my ( $client, $stations, $partial ) = @_;

	# Feed building runs on the single-threaded event loop, so log how long it
	# takes: a slow render here stalls the whole server and is otherwise
	# invisible in the logs (it looks like a client-side timeout).
	my $t0    = Time::HiRes::time();
	my $items = _stationsToOpml( $client, _pickQuality($stations) );
	$log->info( sprintf( 'Built feed of %d stations in %.2fs',
		scalar @{ $stations || [] }, Time::HiRes::time() - $t0 ) );

	# Flag a truncated fetch (see _fetchStationPage) so the user knows the list
	# may be incomplete rather than assuming it's the full result. Carries an
	# image so grid-capable skins keep rendering large artwork tiles (they fall
	# back to a plain list as soon as one item lacks artwork).
	if ( $partial && @$stations ) {
		unshift @$items, {
			name  => cstring( $client, 'PLUGIN_RADIOBROWSER_PARTIAL' ),
			type  => 'text',
			image => 'plugins/RadioBrowser/html/images/icon.png',
		};
	}

	return {
		items  => $items,
		window => {
			menuStyle   => 'album',
			windowStyle => 'icon_list',
		},
	};
}

# ----------------------------------------------------------------------------
# Recently Played
#
# A locally stored, server-wide history of the last _recentCount() stations the
# user actually played. Plays are captured passively by _onPlaylistCmd, which
# observes playlist commands and looks the played URL up in the %URL_UUID map
# (populated by _stationsToOpml) to recover the station uuid. The list
# lives in the 'recent' pref so it survives server restarts.
# ----------------------------------------------------------------------------

# Observer for playlist play/load/add/insert commands. Pulls the played URL from
# the request, recovers the station uuid via _uuidForUrl, records a Recently Played entry, and pings Radio
# Browser's click-count endpoint (the stream URL no longer routes through
# /m3u/url/<uuid>, so that side effect has to be triggered explicitly).
# Passive: it never changes playback, and never dies (a failure here must not
# disrupt the user's play action).
sub _onPlaylistCmd {
	my $request = shift;
	return unless $request;

	eval {
		# For playlist play/load/add/insert the played URL is the '_item' param.
		my $url = $request->getParam('_item');
		if ( defined $url && !ref $url && ( my $uuid = _uuidForUrl($url) ) ) {
			recordRecent( $uuid, $url );
			_apiGet( '/json/url/' . _uri($uuid), sub {}, sub {} );    # fire-and-forget click count
		}
	};
	$log->debug("Radio Browser: recent-capture error: $@") if $@;
}

# Map a played stream url to its station uuid: from this session's listings, or
# from the cache for stations played before a restart (e.g. via a favorite).
# Only played stations are written to the cache.
sub _uuidForUrl {
	my $url = shift;

	my $key = 'rb_url:' . _asciiUrl($url);

	if ( my $uuid = $URL_UUID{$url} ) {
		$cache->set( $key, $uuid, META_TTL );
		return $uuid;
	}

	return $cache->get($key);
}

# Top-level menu handler. Entries saved by v0.3.6 - v0.3.10 have no stream url
# and can't be played, so look those up before rendering.
sub recentStations {
	my ( $client, $cb, $args ) = @_;

	_repairRecent( sub { _renderRecent( $client, $cb ) } );
}

# Fetch the stations behind url-less history entries in batches, then call $done.
# Every successful batch gives its entries a url or drops them (the station is
# gone from the directory), so this ends. On failure they are left for next time.
sub _repairRecent {
	my $done = shift;

	my @uuids = map { $_->{stationuuid} }
		grep { $_->{stationuuid} && !$_->{url_resolved} && !$_->{url} }
		@{ $prefs->get('recent') || [] };
	return $done->() unless @uuids;

	splice( @uuids, UUID_BATCH_SIZE ) if @uuids > UUID_BATCH_SIZE;

	_apiGet(
		'/json/stations/byuuid?uuids=' . join( ',', map { _uri($_) } @uuids ),
		sub {
			my $data = shift;
			return $done->() unless ref $data eq 'ARRAY';

			my %asked = map { $_ => 1 } @uuids;
			my %found = map { $_->{stationuuid} => _recentHash($_) }
				grep { $_->{stationuuid} && ( $_->{url_resolved} || $_->{url} ) } @$data;

			# Re-read the pref: a play may have been recorded meanwhile.
			my @list;
			for my $e ( @{ $prefs->get('recent') || [] } ) {
				my $uuid = $e->{stationuuid} || '';
				if ( $e->{url_resolved} || $e->{url} || !$asked{$uuid} ) {
					push @list, $e;
				}
				elsif ( $found{$uuid} ) {
					push @list, $found{$uuid};
				}
			}
			$prefs->set( 'recent', \@list );

			_repairRecent($done);
		},
		$done,
	);
}

# Render the stored history newest-first, with a Clear action on top. Stored
# entries are already station-shaped, so they flow back through the same
# rendering/playback path as every other station list.
sub _renderRecent {
	my ( $client, $cb ) = @_;

	my $list = [ @{ $prefs->get('recent') || [] } ];
	@$list = @$list[ 0 .. _recentCount() - 1 ] if @$list > _recentCount();    # truncate on read

	my $items = _stationsToOpml( $client, $list );

	# Offer a Clear action only when there is real history (not the NONE item).
	# It carries an image so the grid-capable skins keep rendering large artwork
	# tiles: they fall back to a plain list as soon as one item lacks artwork.
	if ( @$list ) {
		unshift @$items, {
			name  => cstring( $client, 'PLUGIN_RADIOBROWSER_CLEAR_RECENT' ),
			type  => 'link',
			image => 'plugins/RadioBrowser/html/images/icon.png',
			url   => sub {
				my ( $c, $cb2 ) = @_;
				$prefs->set( 'recent', [] );
				recentStations( $c, $cb2 );
			},
		};
	}

	$cb->( {
		items  => $items,
		window => { menuStyle => 'album', windowStyle => 'icon_list' },
	} );
}

# Record a play (by uuid) in the recent list. Metadata is resolved lazily at
# play time: from the rb_meta cache when this station was played before,
# otherwise via one async /json/stations/byuuid lookup. (It used to be
# pre-cached for every station at browse time, but 5000 synchronous cache
# writes per menu render stalled the whole event loop on slow storage.)
sub recordRecent {
	my ( $uuid, $url ) = @_;
	return unless $uuid;

	# Entries cached by v0.3.6 - v0.3.10 lack the stream url; look those up again.
	my $meta = $cache->get( 'rb_meta:' . $uuid );
	if ( $meta && ( $meta->{url_resolved} || $meta->{url} ) ) {
		return _pushRecent($meta);
	}

	# Used when the lookup fails: still playable, just without a proper name.
	my $minimal = { stationuuid => $uuid, name => $uuid, url => $url };

	_apiGet(
		'/json/stations/byuuid/' . _uri($uuid),
		sub {
			my $data = shift;
			my $s = ( ref $data eq 'ARRAY' ) ? $data->[0] : undef;

			return _pushRecent($minimal) unless $s && $s->{stationuuid};

			my $meta = _recentHash($s);
			$cache->set( 'rb_meta:' . $uuid, $meta, META_TTL );
			_pushRecent($meta);
		},
		sub { _pushRecent($minimal) },
	);
}

# Push a station entry onto the front of the recent list: dedupe by uuid so a
# re-play moves it to the top, then cap at _recentCount(). The LMS event loop
# is single-threaded so the read-modify-write needs no locking.
sub _pushRecent {
	my $meta = shift or return;

	my $list = $prefs->get('recent') || [];
	@$list = grep { ( $_->{stationuuid} || '' ) ne $meta->{stationuuid} } @$list;    # dedupe
	unshift @$list, $meta;                                                           # newest first

	my $cap = _recentCount();
	@$list = @$list[ 0 .. $cap - 1 ] if @$list > $cap;               # cap on write

	$prefs->set( 'recent', $list );
}

# Minimal, YAML-safe station shape stored in the recent list and the uuid cache.
# lastcheckok is kept so the hideBroken filter in _stationsToOpml still applies.
sub _recentHash {
	my $s = shift;
	return {
		stationuuid => $s->{stationuuid},
		name        => $s->{name},
		url          => $s->{url},
		url_resolved => $s->{url_resolved},
		bitrate     => $s->{bitrate},
		codec       => $s->{codec},
		countrycode => $s->{countrycode},
		favicon     => $s->{favicon},
		lastcheckok => $s->{lastcheckok},
	};
}

# Max stations remembered in Recently Played (settings-configurable, safe default).
sub _recentCount {
	my $n = $prefs->get('recentCount');
	return ( $n && $n =~ /^\d+$/ && $n > 0 ) ? $n : DEFAULT_RECENT_COUNT;
}

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------

# Percent-encode the non-ASCII characters of a URL, leaving the rest untouched.
# LMS before 9.2 dies with "Wide character in subroutine entry" when it caches a
# station icon URL containing them, which breaks the whole list (issue #17).
sub _asciiUrl {
	my $url = shift;
	$url =~ s/([^\x00-\x7F])/uri_escape_utf8($1)/ge;
	return $url;
}

# Percent-encode a path/query component for the API URL.
sub _uri {
	my $s = shift;
	$s = '' unless defined $s;
	return uri_escape_utf8($s);
}

# Max stations to request per query (settings-configurable, with a safe default).
sub _maxResults {
	my $n = $prefs->get('maxResults');
	return ( $n && $n =~ /^\d+$/ && $n > 0 ) ? $n : DEFAULT_MAX_RESULTS;
}

# Max stations to request for the global Most Voted / Most Played charts. These
# are inherently "top N" lists, so this is kept small by default (settings-
# configurable): requesting the full directory here just blocks rendering.
sub _topResults {
	my $n = $prefs->get('topResults');
	return ( $n && $n =~ /^\d+$/ && $n > 0 ) ? $n : DEFAULT_TOP_RESULTS;
}

# Max tags to show in the Tags browse list (settings-configurable, with a safe default).
sub _maxTags {
	my $n = $prefs->get('maxTags');
	return ( $n && $n =~ /^\d+$/ && $n > 0 ) ? $n : DEFAULT_MAX_TAGS;
}

# Whether to hide stations that failed Radio Browser's last reachability check.
# Defaults to on so broken streams stay out of the listings unless the user opts
# in to showing them via the settings page.
sub _hideBroken {
	my $v = $prefs->get('hideBroken');
	return defined $v ? $v : 1;
}

# Preferred stream quality: 'best' (default), 'medium' or 'low'.
sub _quality {
	my $v = $prefs->get('quality');
	return ( defined $v && $v =~ /^(?:medium|low)$/ ) ? $v : DEFAULT_QUALITY;
}

# Query fragment appended to an existing '?...'-style query string to ask the API
# to omit broken stations. Empty when the user has chosen to show them.
sub _brokenSuffix {
	return _hideBroken() ? '&hidebroken=true' : '';
}

# Which top-level LMS menu the plugin registers under: 'radios' (default, the
# Radio menu) or 'apps' (the Apps/My Apps menu). Read once at initPlugin.
sub _menuLocation {
	my $v = $prefs->get('menuLocation');
	return ( defined $v && $v eq 'apps' ) ? 'apps' : 'radios';
}

# Station-result cache lifetime in seconds (pref stored in minutes).
sub _cacheTTLSecs {
	my $m = $prefs->get('cacheTTL');
	$m = ( $m && $m =~ /^\d+$/ && $m > 0 ) ? $m : DEFAULT_CACHE_TTL_MIN;
	return $m * 60;
}

# ----------------------------------------------------------------------------
# Country detection / resolution
# ----------------------------------------------------------------------------

# Return the active ( $code, $name ) for "local" content: the manual override
# pref if set, otherwise the auto-detected country. Empty list when unknown.
sub _activeCountry {
	my $override = $prefs->get('countryOverride');
	if ( defined $override && $override =~ /^\s*([A-Za-z]{2})\s*$/ ) {
		my $code = uc $1;
		return ( $code, _countryName($code) );
	}

	my $geo = $cache->get('radiobrowser_geo');
	if ( $geo && $geo->{code} ) {
		# Older versions cached the bare code as the name; look that up again.
		my $name = $geo->{name};
		$name = _countryName( $geo->{code} ) if !$name || $name eq $geo->{code};
		return ( $geo->{code}, $name );
	}

	return ();
}

# Map an ISO 3166-1 alpha-2 code to a display name using the cached names
# (populated by _fetchCountries); fall back to the bare code.
sub _countryName {
	my $code = uc( shift || '' );
	return $code unless $code;

	my $names = $cache->get('radiobrowser_country_names') || {};
	return $names->{$code} if $names->{$code};
	return $code;
}

# Kick off async geo-IP detection unless an override is set or we already have a
# cached result. Fire-and-forget: results land in the cache for later menus.
sub _maybeDetectCountry {
	return if $prefs->get('countryOverride');      # override wins; no lookup
	return if $cache->get('radiobrowser_geo');     # already known

	# Try each geo-IP provider in order until one returns a 2-letter country
	# code, then cache { code, name }. All failures are logged and swallowed so
	# the menu never depends on this succeeding.
	my @providers = GEO_PROVIDERS;
	_tryGeoProvider( \@providers );
}

sub _tryGeoProvider {
	my ( $providers ) = @_;

	my $p = shift @$providers;
	unless ( $p ) {
		$log->warn('country auto-detect failed: all geo-IP providers exhausted');
		return;
	}

	my %apiHeaders;
	if ( $p->{lms} ) {
		%apiHeaders = Slim::Utils::Misc->can('apiHeaders') ? Slim::Utils::Misc::apiHeaders(__PACKAGE__) : ('X-LMS-Plugin-ID' => __PACKAGE__);
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $data = eval { JSON::XS::decode_json( $http->content ) };

			my $code = $data && $data->{ $p->{code} };
			if ( $code && $code =~ /^[A-Za-z]{2}$/ ) {
				$code = uc $code;
				# Cache a name only if the provider sent one; otherwise it is
				# looked up by code whenever it's needed.
				my $name = $p->{name} && $data->{ $p->{name} };
				$cache->set( 'radiobrowser_geo', { code => $code, name => $name }, GEO_TTL );
				$log->info("country auto-detected: $code via $p->{url}");
				_maybeFetchCountryNames($code) unless $name;
				return;
			}

			$log->debug("geo-IP $p->{url} returned no usable country; trying next");
			_tryGeoProvider($providers);
		},
		sub {
			my ( $http, $error ) = @_;
			$log->debug("geo-IP $p->{url} failed: " . ( $error || 'unknown' ) . '; trying next');
			_tryGeoProvider($providers);
		},
		{ timeout => 10 },
	)->get( $p->{url}, 'User-Agent' => USER_AGENT, %apiHeaders );
}

1;
