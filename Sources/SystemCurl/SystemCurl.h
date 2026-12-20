#pragma once
#include <curl/curl.h>

// Swift cannot call libcurl's variadic setters. Keep this adapter in the macOS SDK module.
static inline CURL *siesta_get(const char *socket, const char *url, long timeout_ms,
                               curl_write_callback body, curl_write_callback header, void *context) {
    CURL *easy = curl_easy_init();
    if (!easy) return NULL;
    if (curl_easy_setopt(easy, CURLOPT_UNIX_SOCKET_PATH, socket) ||
        curl_easy_setopt(easy, CURLOPT_URL, url) ||
        curl_easy_setopt(easy, CURLOPT_PROXY, "") ||
        curl_easy_setopt(easy, CURLOPT_NOSIGNAL, 1L) ||
        curl_easy_setopt(easy, CURLOPT_TIMEOUT_MS, timeout_ms) ||
        curl_easy_setopt(easy, CURLOPT_CONNECTTIMEOUT_MS, 2000L) ||
        curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, body) ||
        curl_easy_setopt(easy, CURLOPT_WRITEDATA, context) ||
        curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, header) ||
        curl_easy_setopt(easy, CURLOPT_HEADERDATA, context)) {
        curl_easy_cleanup(easy);
        return NULL;
    }
    return easy;
}

static inline CURL *siesta_done(CURLM *multi, int *success) {
    int queued;
    CURLMsg *message = curl_multi_info_read(multi, &queued);
    if (!message) return NULL;
    long status = 0;
    *success = message->msg == CURLMSG_DONE && message->data.result == CURLE_OK &&
        curl_easy_getinfo(message->easy_handle, CURLINFO_RESPONSE_CODE, &status) == CURLE_OK &&
        status == 200;
    return message->easy_handle;
}
