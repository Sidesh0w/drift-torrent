#include <libtorrent/session.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/settings_pack.hpp>
#include <chrono>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <iostream>
#include <sstream>
#include <map>
#include <memory>
#include <iomanip>

namespace lt = libtorrent;
std::string decode(std::string const& s) {
    std::string out;
    if (s.size()%2) throw std::runtime_error("Invalid input");
    for (size_t i=0;i<s.size();i+=2) out += char(std::stoi(s.substr(i,2),nullptr,16));
    return out;
}
std::string encode(std::string const& s) {
    static char const* digits="0123456789abcdef";
    std::string out;
    for (unsigned char c:s) { out+=digits[c>>4]; out+=digits[c&15]; }
    return out;
}
int main() {
    lt::settings_pack settings;
    settings.set_int(lt::settings_pack::alert_mask, lt::alert_category::error | lt::alert_category::storage);
    lt::session session(settings);
    std::map<std::string,lt::torrent_handle> handles;
    std::map<std::string,std::pair<std::string,std::string>> moves;
    std::map<std::string,std::string> move_tokens;
    auto record_moves = [&](std::vector<lt::alert*> const& alerts) {
        for (auto a: alerts) {
            auto moved=lt::alert_cast<lt::storage_moved_alert>(a);
            auto failed=lt::alert_cast<lt::storage_moved_failed_alert>(a);
            if (!moved && !failed) continue;
            auto const& h=moved ? moved->handle : failed->handle;
            for (auto const& entry: handles) if (entry.second==h) {
                moves[entry.first] = moved ? std::make_pair(std::string("Moved"),std::string())
                    : std::make_pair(std::string("Failed"), failed->error.value() == 0
                        ? std::string("The destination may already contain a file with the same name.")
                        : failed->error.message());
                break;
            }
        }
    };
    std::string line;
    while (std::getline(std::cin,line)) {
        try {
            std::vector<lt::alert*> recent;
            session.pop_alerts(&recent);
            record_moves(recent);
            std::vector<std::string> fields;
            std::stringstream stream(line);
            std::string field;
            while (std::getline(stream,field,'\t')) fields.push_back(field);
            auto const& cmd=fields.at(0);
            auto const& id=fields.at(1);
            if (cmd=="ADD") {
                if (!handles.count(id)) {
                    auto source=decode(fields.at(2));
                    lt::add_torrent_params p;
                    if (source.rfind("magnet:",0)==0) p=lt::parse_magnet_uri(source);
                    else p.ti=std::make_shared<lt::torrent_info>(source);
                    p.save_path=decode(fields.at(3));
                    p.flags &= ~lt::torrent_flags::auto_managed;
                    if (fields.at(4)=="1") p.flags |= lt::torrent_flags::paused;
                    else p.flags &= ~lt::torrent_flags::paused;
                    handles.emplace(id,session.add_torrent(std::move(p)));
                }
            } else if (cmd=="REMOVE") {
                auto it=handles.find(id);
                if (it!=handles.end()) { session.remove_torrent(it->second); handles.erase(it); moves.erase(id); move_tokens.erase(id); }
            } else if (cmd=="SETTINGS") {
                int down=std::stoi(fields.at(2)), up=std::stoi(fields.at(3));
                if (down<0 || up<0) throw std::runtime_error("Invalid speed limit");
                lt::settings_pack limits;
                limits.set_int(lt::settings_pack::download_rate_limit,down);
                limits.set_int(lt::settings_pack::upload_rate_limit,up);
                session.apply_settings(limits);
            } else if (cmd=="MOVE") {
                if (moves[id].first=="Moving") throw std::runtime_error("A move is already in progress.");
                auto path=decode(fields.at(2));
                if (path.empty() || path[0]!='/') throw std::runtime_error("Choose an absolute folder path.");
                auto token=fields.at(3);
                handles.at(id).move_storage(path,lt::move_flags_t::fail_if_exist);
                moves[id] = {"Moving",""};
                move_tokens[id] = token;
            } else if (cmd=="DELETE") {
                auto h=handles.at(id);
                auto hashes=h.info_hashes();
                session.remove_torrent(h,lt::session_handle::delete_files);
                handles.erase(id);
                bool finished=false;
                auto deadline=std::chrono::steady_clock::now()+std::chrono::seconds(60);
                while (!finished && std::chrono::steady_clock::now()<deadline) {
                    session.wait_for_alert(std::chrono::seconds(1));
                    std::vector<lt::alert*> alerts;
                    session.pop_alerts(&alerts);
                    record_moves(alerts);
                    for (auto a:alerts) {
                        if (auto d=lt::alert_cast<lt::torrent_deleted_alert>(a); d && d->info_hashes==hashes) {
                            finished=true;
                        } else if (auto f=lt::alert_cast<lt::torrent_delete_failed_alert>(a); f && f->info_hashes==hashes) {
                            std::cout<<"WARN\t"<<encode("Torrent removed, but file deletion failed: "+f->error.message())<<std::endl;
                            finished=true;
                            goto next_command;
                        }
                    }
                }
                if (!finished) {
                    std::cout<<"WARN\t"<<encode("Torrent removed. File deletion has not been confirmed.")<<std::endl;
                    continue;
                }
            } else if (cmd=="RECHECK") handles.at(id).force_recheck();
            else if (cmd=="COPY") {
                std::cout<<"VALUE\t"<<encode(lt::make_magnet_uri(handles.at(id)))<<std::endl;
                continue;
            } else if (cmd=="PAUSE") handles.at(id).pause();
            else if (cmd=="RESUME") handles.at(id).resume();
            else if (cmd=="STATUS") {
                auto st=handles.at(id).status();
                std::string state;
                if (st.errc) state="Error";
                else if (st.flags & lt::torrent_flags::paused) state="Paused";
                else if (st.state==lt::torrent_status::seeding) state="Seeding";
                else if (st.state==lt::torrent_status::finished) state="Finished";
                else if (st.state==lt::torrent_status::checking_files || st.state==lt::torrent_status::checking_resume_data) state="Checking";
                else if (st.state==lt::torrent_status::downloading_metadata) state="Finding metadata";
                else state="Downloading";
                std::cout<<"STATUS\t"<<encode(st.name)<<"\t"<<st.progress<<"\t"<<st.download_rate<<"\t"<<st.upload_rate<<"\t"<<st.num_peers<<"\t"<<encode(state)<<"\t"<<encode(st.errc ? st.errc.message() : "")<<"\t"<<st.all_time_upload<<"\t"<<st.total_wanted<<"\t"<<encode(moves[id].first)<<"\t"<<encode(moves[id].second)<<"\t"<<move_tokens[id]<<std::endl;
                continue;
            }
            std::cout<<"OK"<<std::endl;
        next_command: ;
        } catch (std::exception const& e) { std::cout<<"ERR\t"<<encode(e.what())<<std::endl; }
    }
}
