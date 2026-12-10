import Foundation

enum UserPlaylistRepositoryError: Error, Sendable, Equatable {
    case unexpectedStatus(Int)
    /// `fetchSongs`' 200 response arrived with no `playlist` sibling key —
    /// shouldn't happen (the endpoint 404s first if the playlist itself is
    /// missing), but `UserPlaylistSongsResponseDTO.toDomain()` has no domain
    /// default worth inventing for a missing owner.
    case missingPlaylist
    /// A non-200 response that carried a server `message` (Dart toasts it).
    case rejected(message: String)
}

final class RemoteUserPlaylistRepository: UserPlaylistRepository {
    private let client: HTTPClient

    init(client: HTTPClient) {
        self.client = client
    }

    func fetchPlaylists(page: Int) async throws -> Paginated<UserPlaylist> {
        let response = try await client.sendReadSnapshot(.userPlaylists(page: page), snapshot: page == 1)
        guard response.statusCode == 200 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        let decoded = try JSONDecoder().decode(UserPlaylistsResponseDTO.self, from: response.data)
        return decoded.toDomain()
    }

    func fetchPlaylist(id: String) async throws -> UserPlaylist {
        let response = try await client.sendReadSnapshot(.userPlaylist(id: id))
        guard response.statusCode == 200 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        let decoded = try JSONDecoder().decode(UserPlaylistResponseDTO.self, from: response.data)
        return decoded.data.toDomain()
    }

    func createPlaylist(title: String, songID: String?) async throws -> UserPlaylist {
        let body = try JSONEncoder().encode(CreateUserPlaylistRequest(title: title, songId: songID))
        let response = try await client.send(.createUserPlaylist, body: body)
        guard response.statusCode == 200 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        let decoded = try JSONDecoder().decode(UserPlaylistResponseDTO.self, from: response.data)
        return decoded.data.toDomain()
    }

    func renamePlaylist(id: String, title: String) async throws -> UserPlaylist {
        let body = try JSONEncoder().encode(RenameUserPlaylistRequest(title: title))
        let response = try await client.send(.renameUserPlaylist(id: id), body: body)
        guard response.statusCode == 200 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        let decoded = try JSONDecoder().decode(UserPlaylistResponseDTO.self, from: response.data)
        return decoded.data.toDomain()
    }

    func deletePlaylist(id: String) async throws {
        let response = try await client.send(.deleteUserPlaylist(id: id))
        guard response.statusCode == 200 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
    }

    func attachSongs(playlistID: String, songIDs: [String]) async throws {
        let body = try JSONEncoder().encode(UserPlaylistSongIdsRequest(songIds: songIDs))
        let response = try await client.send(.attachSongsToPlaylist(playlistId: playlistID), body: body)
        // `attachSongsToPlaylist` (`userPlaylist.controller.js`) returns a
        // confirmed quirk: `401 "All songs are already in playlist"` when
        // every requested id is already attached — a real, intentional
        // response for an otherwise-successful no-op, not an auth failure.
        guard response.statusCode == 200 || response.statusCode == 401 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        // The 401 no-op attached nothing, so no new cover is coming.
        if response.statusCode == 200 {
            await Self.expectCoverRebuild(playlistID: playlistID, responseData: response.data)
        }
    }

    func detachSongs(playlistID: String, songIDs: [String]) async throws {
        let body = try JSONEncoder().encode(UserPlaylistSongIdsRequest(songIds: songIDs))
        let response = try await client.send(.detachSongsFromPlaylist(playlistId: playlistID), body: body)
        guard response.statusCode == 200 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        await Self.expectCoverRebuild(playlistID: playlistID, responseData: response.data)
    }

    /// Attach / detach answer before the server rebuilds the collage, with the
    /// playlist's OLD cover in `playlist.image`. Hand that to
    /// `PlaylistCoverWatch`, so the screens showing this playlist keep
    /// re-checking until the new cover lands instead of relying on the
    /// best-effort silent push alone.
    private static func expectCoverRebuild(playlistID: String, responseData: Data) async {
        let json = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any]
        let playlist = json?["playlist"] as? [String: Any]
        let staleImage = playlist?["image"] as? String
        await MainActor.run {
            PlaylistCoverWatch.shared.expectRebuild(playlistID: playlistID, staleImage: staleImage)
        }
    }

    func fetchSongs(playlistID: String, page: Int, sort: String?) async throws -> UserPlaylistSongsPage {
        let response = try await client.sendReadSnapshot(.userPlaylistSongs(playlistId: playlistID, page: page, sort: sort), snapshot: page == 1)
        guard response.statusCode == 200 else {
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        let decoded = try JSONDecoder().decode(UserPlaylistSongsResponseDTO.self, from: response.data)
        guard let page = decoded.toDomain() else {
            throw UserPlaylistRepositoryError.missingPlaylist
        }
        return page
    }

    func toggleVisibility(id: String) async throws -> UserPlaylist {
        let response = try await client.send(.toggleUserPlaylistVisibility(id: id))
        guard response.statusCode == 200 else {
            if let message = Self.message(in: response.data) {
                throw UserPlaylistRepositoryError.rejected(message: message)
            }
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        let decoded = try JSONDecoder().decode(UserPlaylistResponseDTO.self, from: response.data)
        return decoded.data.toDomain()
    }

    func toggleFollow(id: String) async throws -> String {
        let response = try await client.send(.toggleFollowUserPlaylist(id: id))
        let message = Self.message(in: response.data)
        guard response.statusCode == 200 else {
            if let message { throw UserPlaylistRepositoryError.rejected(message: message) }
            throw UserPlaylistRepositoryError.unexpectedStatus(response.statusCode)
        }
        return message ?? ""
    }

    private static func message(in data: Data) -> String? {
        (try? JSONDecoder().decode(UserPlaylistMessageDTO.self, from: data))?.message
    }
}
