#include "MediaTags.h"
#include <taglib/fileref.h>
#include <taglib/tag.h>
#include <taglib/tvariant.h>
#include <taglib/tpropertymap.h>
#include <cstdlib>

void m3_album_position(const char *path, int *disc, int *track) {
    *disc = *track = 0;
    try {
        TagLib::FileRef file(path, false);
        if(file.isNull() || !file.tag()) return;
        // DISCNUMBER may be a fraction such as "2/3".
        const auto value = file.properties().value("DISCNUMBER").toString().to8Bit(true);
        long number = std::strtol(value.c_str(), nullptr, 10);
        if(number > 0 && number < 10000) *disc = static_cast<int>(number);
        if(file.tag()->track() < 10000) *track = static_cast<int>(file.tag()->track());
    } catch(...) {}
}

bool m3_write_tags(const char *path, const char *title, const char *artist, bool movie,
                   const uint8_t *jpeg, unsigned int length, const char *keys, const char *values) {
    using namespace TagLib;
    try {
        const String name(title, String::UTF8), performer(artist, String::UTF8);
        const auto fields = StringList::split(String(keys, String::UTF8), "\n");
        const auto contents = StringList::split(String(values, String::UTF8), "\n");
        if(fields.size() != contents.size()) return false;
        const ByteVector bytes = length ? ByteVector(reinterpret_cast<const char *>(jpeg), length) : ByteVector();
        {
            FileRef file(path, false);
            if (file.isNull() || !file.tag()) return false;
            file.tag()->setTitle(name);
            if (movie) {
                auto properties = file.properties();
                if (!performer.isEmpty()) properties.replace("DIRECTOR", StringList(performer));
                else properties.erase("DIRECTOR");
                if (file.setProperties(properties).contains("DIRECTOR")) return false;
            } else file.tag()->setArtist(performer);
            if (*keys) {
                auto properties = file.properties();
                for(unsigned i = 0; i < fields.size(); ++i)
                    properties.replace(fields[i], StringList(contents[i]));
                auto rejected = file.setProperties(properties);
                for(const auto &key : fields) if(rejected.contains(key)) return false;
            }
            if (length) {
                VariantMap front;
                front["data"] = bytes;
                front["mimeType"] = String("image/jpeg");
                front["pictureType"] = String("Front Cover");
                List<VariantMap> pictures;
                pictures.append(front);
                for (const auto &picture : file.complexProperties("PICTURE")) {
                    auto type = picture.value("pictureType").toString();
                    if (!type.isEmpty() && type != "Front Cover" && type != "Other")
                        pictures.append(picture);
                }
                if (!file.setComplexProperties("PICTURE", pictures)) return false;
            }
            if (!file.save()) return false;
        }
        FileRef saved(path, false);
        if (saved.isNull() || !saved.tag() || saved.tag()->title() != name) return false;
        if (*keys) {
            const auto properties = saved.properties();
            for(unsigned i = 0; i < fields.size(); ++i)
                if(properties.value(fields[i]).toString() != contents[i]) return false;
        }
        if (movie ? saved.properties().value("DIRECTOR").toString() != performer :
                    saved.tag()->artist() != performer) return false;
        if (!length) return true;
        for (const auto &picture : saved.complexProperties("PICTURE"))
            if (picture.value("data").toByteVector() == bytes) return true;
    } catch (...) { return false; }
    return false;
}
