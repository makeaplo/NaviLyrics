import Foundation

/// A small in-process library used by the hidden development entry point.
/// It never touches the real Navidrome account or network.
@MainActor
final class SubsonicDemoState {
    let albums: [SubsonicAlbum]
    let artists: [SubsonicArtist]
    var songsByAlbum: [String: [SubsonicSong]]
    var playlists: [SubsonicPlaylist]
    var playlistSongs: [String: [SubsonicSong]]
    var favorites: [SubsonicSong]

    init() {
        let firstAlbum = SubsonicAlbum(
            id: "demo-album-midnight",
            title: "Midnight Signals",
            artist: "NaviLyrics Studio",
            coverArt: "demo-cover-midnight",
            year: 2024
        )
        let secondAlbum = SubsonicAlbum(
            id: "demo-album-afterglow",
            title: "Afterglow Letters",
            artist: "NaviLyrics Studio",
            coverArt: "demo-cover-afterglow",
            year: 2023
        )

        let midnightSongs = [
            SubsonicSong(
                id: "demo-song-first-light",
                title: "First Light",
                artist: firstAlbum.artist,
                album: firstAlbum.title,
                duration: 214,
                suffix: "aac",
                bitRate: 256,
                coverArt: firstAlbum.coverArt,
                isStarred: true
            ),
            SubsonicSong(
                id: "demo-song-city-rain",
                title: "City Rain",
                artist: firstAlbum.artist,
                album: firstAlbum.title,
                duration: 187,
                suffix: "flac",
                bitRate: 960,
                coverArt: firstAlbum.coverArt,
                isStarred: false
            ),
            SubsonicSong(
                id: "demo-song-slow-orbit",
                title: "Slow Orbit",
                artist: firstAlbum.artist,
                album: firstAlbum.title,
                duration: 246,
                suffix: "mp3",
                bitRate: 320,
                coverArt: firstAlbum.coverArt,
                isStarred: true
            ),
        ]
        let afterglowSongs = [
            SubsonicSong(
                id: "demo-song-paper-moon",
                title: "Paper Moon",
                artist: secondAlbum.artist,
                album: secondAlbum.title,
                duration: 201,
                suffix: "flac",
                bitRate: 960,
                coverArt: secondAlbum.coverArt,
                isStarred: false
            ),
            SubsonicSong(
                id: "demo-song-soft-static",
                title: "Soft Static",
                artist: secondAlbum.artist,
                album: secondAlbum.title,
                duration: 173,
                suffix: "aac",
                bitRate: 256,
                coverArt: secondAlbum.coverArt,
                isStarred: false
            ),
            SubsonicSong(
                id: "demo-song-homeward",
                title: "Homeward",
                artist: secondAlbum.artist,
                album: secondAlbum.title,
                duration: 229,
                suffix: "mp3",
                bitRate: 320,
                coverArt: secondAlbum.coverArt,
                isStarred: true
            ),
        ]

        albums = [firstAlbum, secondAlbum]
        artists = [
            SubsonicArtist(
                id: "demo-artist-studio",
                name: "NaviLyrics Studio",
                albumCount: albums.count
            )
        ]
        songsByAlbum = [
            firstAlbum.id: midnightSongs,
            secondAlbum.id: afterglowSongs,
        ]

        let playlistID = "demo-playlist-late-night"
        playlists = [
            SubsonicPlaylist(
                id: playlistID,
                name: "深夜漫游",
                songCount: 3,
                coverArt: firstAlbum.coverArt
            )
        ]
        playlistSongs = [
            playlistID: [
                midnightSongs[0],
                afterglowSongs[0],
                afterglowSongs[2],
            ]
        ]
        favorites = [midnightSongs[0], midnightSongs[2], afterglowSongs[2]]
    }

    var allSongs: [SubsonicSong] {
        albums.flatMap { songsByAlbum[$0.id] ?? [] }
    }

    func song(withID id: String) -> SubsonicSong? {
        allSongs.first { $0.id == id }
    }

    func updateFavorite(songID: String, isFavorite: Bool) {
        guard let original = song(withID: songID) else { return }
        var updated = original
        updated.isStarred = isFavorite
        favorites.removeAll { $0.id == songID }
        if isFavorite {
            favorites.insert(updated, at: 0)
        }

        for albumID in Array(songsByAlbum.keys) {
            songsByAlbum[albumID] = songsByAlbum[albumID]?.map { song in
                guard song.id == songID else { return song }
                var song = song
                song.isStarred = isFavorite
                return song
            }
        }
        for playlistID in Array(playlistSongs.keys) {
            playlistSongs[playlistID] = playlistSongs[playlistID]?.map {
                song in
                guard song.id == songID else { return song }
                var song = song
                song.isStarred = isFavorite
                return song
            }
        }
    }

    func refreshPlaylist(_ playlistID: String) {
        guard let index = playlists.firstIndex(where: { $0.id == playlistID }) else {
            return
        }
        let playlist = playlists[index]
        playlists[index] = SubsonicPlaylist(
            id: playlist.id,
            name: playlist.name,
            songCount: playlistSongs[playlistID]?.count ?? 0,
            coverArt: playlist.coverArt
        )
    }

    static func sampleLyrics(artist: String, title: String) -> SubsonicLyricsResult {
        if title == "City Rain" {
            // Untranslated English demo track so AI translation can be tested in Demo Mode.
            return .structured([
                SubsonicStructuredLyrics(
                    displayArtist: artist,
                    displayTitle: title,
                    lang: "en",
                    kind: "main",
                    synced: true,
                    line: [
                        SubsonicStructuredLyricLine(start: 0, value: "Neon reflections melt into the midnight rain"),
                        SubsonicStructuredLyricLine(start: 7_000, value: "Subway windows blur the avenues we used to know"),
                        SubsonicStructuredLyricLine(start: 14_000, value: "Every distant siren fades into a gentle refrain"),
                        SubsonicStructuredLyricLine(start: 21_000, value: "Stay beneath the awning till the morning starts to glow"),
                    ],
                    cueLine: nil
                ),
            ])
        }
        return .structured([
            SubsonicStructuredLyrics(
                displayArtist: artist,
                displayTitle: title,
                lang: "en",
                kind: "main",
                synced: true,
                line: [
                    SubsonicStructuredLyricLine(start: 0, value: "City lights are waking slowly"),
                    SubsonicStructuredLyricLine(start: 7_000, value: "Footsteps echo through the blue"),
                    SubsonicStructuredLyricLine(start: 14_000, value: "Every quiet road is glowing"),
                    SubsonicStructuredLyricLine(start: 21_000, value: "I keep finding my way to you"),
                ],
                cueLine: nil
            ),
            SubsonicStructuredLyrics(
                displayArtist: artist,
                displayTitle: title,
                lang: "zh",
                kind: "translation",
                synced: true,
                line: [
                    SubsonicStructuredLyricLine(start: 0, value: "城市灯火慢慢醒来"),
                    SubsonicStructuredLyricLine(start: 7_000, value: "脚步声穿过蓝色夜幕"),
                    SubsonicStructuredLyricLine(start: 14_000, value: "每条安静的路都在发光"),
                    SubsonicStructuredLyricLine(start: 21_000, value: "我总能找到通往你的方向"),
                ],
                cueLine: nil
            ),
        ])
    }
}
