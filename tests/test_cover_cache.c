#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "cache.h"
#include "core/net.h"
#include "http/http_server.h"
#include "mutex_manager.h"
#include "toniesJson.h"
#include "web.h"

error_t handleCacheDownload(HttpConnection *, const char_t *, const char_t *, client_ctx_t *);
void tonies_deinit_base(toniesJson_item_t *, size_t *);

static const char local_cover[] = "/custom_img/cover.png";
static const char legacy_link[] = "/cache/77A314FF68137E2ACDF9523D2603EE2842FA41A30FBAA88EEC823625BDBFCDAB.png";
static const char remote_cover[] = "https://covers.example.invalid/cover.png";
static unsigned downloads;
static unsigned redirects;

error_t __wrap_web_download(const char *url, const char *filename, uint32_t *status)
{
    /* A single call for a local cover fails the test, even if it would have
       been rejected by the real URL parser before reaching the network. */
    assert(strcmp(url, remote_cover) == 0);
    downloads++;
    FILE *cover = fopen(filename, "wb");
    assert(cover);
    assert(fputs("cached cover", cover) >= 0);
    assert(fclose(cover) == 0);
    *status = 200;
    return NO_ERROR;
}

error_t __wrap_httpSendRedirectResponse(HttpConnection *connection, uint_t status, const char_t *location)
{
    (void)connection;
    assert(status == 301);
    assert(strcmp(location, local_cover) == 0);
    redirects++;
    return NO_ERROR;
}

static void test_preload(bool preload)
{
    settings_set_bool("tonie_json.cache_preload", preload);
    downloads = 0;
    redirects = 0;

    toniesJson_item_t *items = NULL;
    size_t count = 0;
    tonies_readJson("catalog.json", &items, &count);
    assert(count == 4);
    assert(downloads == (preload ? 1U : 0U));
    assert(strcmp(items[0].picture, local_cover) == 0);
    assert(strcmp(items[1].picture, local_cover) == 0);

    cache_entry_t *local = cache_fetch_by_url(local_cover);
    assert(local);
    assert(strcmp(local->cached_url, legacy_link) == 0);
    assert(handleCacheDownload(NULL, legacy_link, "", NULL) == NO_ERROR);
    assert(redirects == 1);

    cache_entry_t *remote = cache_fetch_by_url(remote_cover);
    assert(remote);
    assert(strcmp(items[2].picture, remote->cached_url) == 0);
    assert(strcmp(items[3].picture, remote->cached_url) == 0);
    assert(cache_fetch_by_path(remote->cached_url) == remote);
    assert(remote->exists && downloads == 1);
    assert(cache_fetch_by_path(remote->cached_url) == remote);
    assert(downloads == 1);

    assert(unlink(remote->file_path) == 0);
    tonies_deinit_base(items, &count);
    cache_deinit();
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    assert(chdir(argv[1]) == 0);
    assert(mkdir("config", 0700) == 0);
    assert(mkdir("data", 0700) == 0);
    assert(mkdir("data/cache", 0700) == 0);
    mutex_manager_init();
    assert(settings_init(argv[1], argv[1]) == NO_ERROR);
    settings_set_bool("tonie_json.cache_images", true);

    FILE *catalog = fopen("catalog.json", "w");
    assert(catalog);
    assert(fprintf(catalog, "[{\"pic\":\"%s\"},{\"pic\":\"%s\"},{\"pic\":\"%s\"},{\"pic\":\"%s\"}]",
                   local_cover, local_cover, remote_cover, remote_cover) > 0);
    assert(fclose(catalog) == 0);

    test_preload(false);
    test_preload(true);
    settings_deinit();
    mutex_manager_deinit();
    puts("PASS: local cover redirects and remote cover fetches with preload on and off");
    return 0;
}
