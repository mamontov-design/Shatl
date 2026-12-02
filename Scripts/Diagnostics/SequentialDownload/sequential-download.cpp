// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
// Local piece-order experiment with Shatl's vendored libtorrent.
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/version.hpp>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <random>
#include <thread>
#include <set>
#include <chrono>
#include <cstdint>
namespace lt = libtorrent;
namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;
constexpr int size = 256 * 1024, count = 256, rate = 2 * 1024 * 1024;
lt::settings_pack settings() {
    auto p = lt::default_settings();
    p.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
    p.set_bool(lt::settings_pack::enable_dht, false);
    p.set_bool(lt::settings_pack::enable_lsd, false);
    p.set_bool(lt::settings_pack::enable_upnp, false);
    p.set_bool(lt::settings_pack::enable_natpmp, false);
    p.set_bool(lt::settings_pack::enable_outgoing_utp, false);
    p.set_bool(lt::settings_pack::enable_incoming_utp, false);
    // Relevant Orbit settings. Piece picker parameters retain their defaults.
    p.set_int(lt::settings_pack::connections_limit, 500);
    p.set_int(lt::settings_pack::max_peerlist_size, 3000);
    p.set_int(lt::settings_pack::max_paused_peerlist_size, 1000);
    p.set_int(lt::settings_pack::send_buffer_watermark, 1024 * 1024);
    p.set_int(lt::settings_pack::send_buffer_watermark_factor, 150);
    p.set_int(lt::settings_pack::max_queued_disk_bytes, 16 * 1024 * 1024);
    p.set_int(lt::settings_pack::connection_speed, 50);
    p.set_int(lt::settings_pack::mixed_mode_algorithm, lt::settings_pack::prefer_tcp);
    p.set_int(lt::settings_pack::disk_write_mode, lt::settings_pack::always_pwrite);
    p.set_int(lt::settings_pack::alert_mask,
        static_cast<int>(static_cast<std::uint32_t>(
            lt::alert_category::piece_progress | lt::alert_category::error | lt::alert_category::status)));
    return p;
}
int main(int argc, char** argv) try {
    if (argc != 2 || fs::exists(argv[1])) throw std::runtime_error("Supply a NEW output directory");
    fs::path root = fs::absolute(argv[1]);
    fs::create_directories(root / "seed");
    std::mt19937 rng(20261119);
    std::ofstream payload(root / "seed/payload.bin", std::ios::binary);
    std::vector<char> block(size);
    for (int i=0; i<count; ++i) {
        for (auto& c : block) c = static_cast<char>(rng() & 255);
        payload.write(block.data(), block.size());
    }
    payload.close();
    std::vector<lt::create_file_entry> files;
    files.emplace_back("payload.bin", int64_t(size)*count);
    lt::create_torrent creator(std::move(files), size, lt::create_torrent::v1_only);
    lt::set_piece_hashes(creator, (root/"seed").string());
    std::vector<char> encoded;
    lt::bencode(std::back_inserter(encoded), creator.generate());
    auto info = std::make_shared<lt::torrent_info>(encoded.data(), int(encoded.size()));
    std::ofstream(root/"fixture.torrent", std::ios::binary).write(encoded.data(), encoded.size());
    std::ofstream events(root/"pieces.csv"), summary(root/"summary.csv");
    events << "trial,sequential,ordinal,piece,elapsed_ms,completed,prefix_pieces\n";
    summary << "trial,sequential,target_percent,completed,prefix_pieces,elapsed_ms\n";
    std::cout << "libtorrent=" << LIBTORRENT_VERSION << " pieces=" << count
              << " piece_bytes=" << size << " per_torrent_download_limit=" << rate << std::endl;
    for (int trial=1; trial<=3; ++trial) {
        // Alternate mode order to avoid consistently favoring one with warm caches.
        for (bool sequential : (trial%2 ? std::vector<bool>{false,true} : std::vector<bool>{true,false})) {
            auto folder=root/("trial-"+std::to_string(trial)+(sequential?"-on":"-off"));
            fs::create_directory(folder);
            lt::session seed(settings()), client(settings());
            lt::add_torrent_params sp;
            sp.ti=info; sp.save_path=(root/"seed").string();
            sp.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::auto_managed);
            auto sh=seed.add_torrent(sp);
            auto deadline=Clock::now()+std::chrono::seconds(90);
            while (!sh.status().is_seeding) {
                if (Clock::now()>deadline) throw std::runtime_error("Seed preparation timeout");
                std::this_thread::sleep_for(std::chrono::milliseconds(20));
            }
            lt::add_torrent_params cp;
            cp.ti=info; cp.save_path=folder.string();
            cp.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::auto_managed);
            if (sequential) cp.flags |= lt::torrent_flags::sequential_download;
            else cp.flags &= ~lt::torrent_flags::sequential_download;
            cp.download_limit=rate; cp.max_connections=120;
            cp.file_priorities={lt::default_priority};
            auto h=client.add_torrent(cp);
            if (bool(h.flags() & lt::torrent_flags::sequential_download)!=sequential)
                throw std::runtime_error("Flag mismatch");
            auto started=Clock::now();
            h.connect_peer({lt::make_address("127.0.0.1"), seed.listen_port()});
            std::set<int> have;
            int prefix=0, threshold=0;
            int const targets[]={5,13,21,30,48};
            bool done=false;
            while (!done) {
                if (Clock::now()-started>std::chrono::seconds(90)) throw std::runtime_error("Download timeout");
                client.wait_for_alert(std::chrono::milliseconds(100));
                std::vector<lt::alert*> alerts;
                client.pop_alerts(&alerts);
                for (auto* a : alerts) {
                    if (auto* error=lt::alert_cast<lt::torrent_error_alert>(a)) throw std::runtime_error(error->message());
                    auto* piece=lt::alert_cast<lt::piece_finished_alert>(a);
                    if (!piece || piece->handle!=h || done) continue;
                    if (!have.insert(int(piece->piece_index)).second) continue;
                    while (have.count(prefix)) ++prefix;
                    auto ms=std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now()-started).count();
                    events<<trial<<','<<sequential<<','<<have.size()<<','<<int(piece->piece_index)
                          <<','<<ms<<','<<have.size()<<','<<prefix<<'\n';
                    if (int(have.size())*100>=targets[threshold]*count) {
                        summary<<trial<<','<<sequential<<','<<targets[threshold]<<','<<have.size()<<','<<prefix<<','<<ms<<'\n';
                        std::cout<<"trial="<<trial<<" sequential="<<sequential<<" target="<<targets[threshold]
                                 <<"% have="<<have.size()<<" prefix="<<prefix<<" ms="<<ms<<std::endl;
                        if (++threshold==5) { done=true; h.pause(); }
                    }
                }
            }
            events.flush(); summary.flush();
        }
    }
    return 0;
} catch (std::exception const& e) {
    std::cerr<<e.what()<<std::endl; return 1;
}
