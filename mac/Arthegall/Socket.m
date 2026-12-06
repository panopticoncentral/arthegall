#import "Socket.h"
#import <curl/curl.h>

void AGInitSocket(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        curl_global_init(CURL_GLOBAL_DEFAULT);
    });
}

static size_t appendBytes(char *bytes, size_t size, size_t count, void *context) {
    NSMutableData *response = (__bridge NSMutableData *)context;
    [response appendBytes:bytes length:size * count];
    return size * count;
}

// libcurl handles HTTP framing (including chunked history) on the private socket.
NSData *AGPost(NSString *socketPath, NSData *body, NSError **error) {
    AGInitSocket();
    CURL *curl = curl_easy_init();
    NSMutableData *response = [NSMutableData data];
    char reason[CURL_ERROR_SIZE] = {0};
    CURLcode status = CURLE_FAILED_INIT;
    long httpCode = 0;
    if (curl) {
        struct curl_slist *headers = curl_slist_append(NULL, "Content-Type: application/json");
        curl_easy_setopt(curl, CURLOPT_URL, "http://localhost/");
        curl_easy_setopt(curl, CURLOPT_PROXY, "");
        curl_easy_setopt(curl, CURLOPT_UNIX_SOCKET_PATH, socketPath.fileSystemRepresentation);
        curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(curl, CURLOPT_TIMEOUT, 30L);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body.bytes);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body.length);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, appendBytes);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, (__bridge void *)response);
        curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, reason);
        status = curl_easy_perform(curl);
        if (status == CURLE_OK) {
            curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &httpCode);
        }
        curl_slist_free_all(headers);
        curl_easy_cleanup(curl);
    }
    if (status == CURLE_OK) {
        if (httpCode == 200 || httpCode == 400) return response;
        if (error) {
            NSString *message = [NSString stringWithFormat:@"Unexpected response from the operator socket (HTTP %ld).", httpCode];
            *error = [NSError errorWithDomain:@"Arthegall.Socket" code:httpCode
                                     userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        return nil;
    }
    if (error) {
        NSString *message = [NSString stringWithUTF8String:reason[0] ? reason : curl_easy_strerror(status)];
        *error = [NSError errorWithDomain:@"Arthegall.Socket" code:status
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}
