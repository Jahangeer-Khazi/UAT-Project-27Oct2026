import { LightningElement, api , track} from 'lwc';
import { NavigationMixin } from 'lightning/navigation';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import sendEnvelope from '@salesforce/apex/EmbeddedSigningController.sendEnvelope';
import getEmbeddedSigningUrl from '@salesforce/apex/EmbeddedSigningController.getEmbeddedSigningUrl';
import getRecipientPreviewUrl from '@salesforce/apex/EmbeddedSigningController.getRecipientPreviewUrl';
import LightningConfirm from 'lightning/confirm';
import getCustomerEmailDetails from '@salesforce/apex/EmbeddedSigningController.getCustomerEmailDetails';
import sendEnvelopeToCustomerEmail from '@salesforce/apex/EmbeddedSigningController.sendEnvelopeToCustomerEmail';
import startPackDownload from '@salesforce/apex/EmbeddedSigningController.startPackDownload';
import getPackDownloadStatus from '@salesforce/apex/EmbeddedSigningController.getPackDownloadStatus';
// COMMENTED OUT: View Documents (replaced by the "Generate Documents" quick action, LWC newLoanDocusignDocs)
// import getSignedDocuments from '@salesforce/apex/DocuSignDocumentViewerController.getSignedDocuments';
// import getSignedFileContent from '@salesforce/apex/DocuSignDocumentViewerController.getSignedFileContent';
// import { loadScript } from 'lightning/platformResourceLoader';
// import PDF_LIB from '@salesforce/resourceUrl/pdfMergeLibrary'; // pdf-lib, already used by documentPreviewAndDownload

const POLL_INTERVAL_MS = 3000;
const POLL_MAX_ATTEMPTS = 60; // about 3 minutes

// // View Documents: all Manager's Cheque pages are shown as ONE row (ila and Alburaq file names)
// const MANAGER_CHEQUE_PATTERN = /manager['\u2019]?s[\s_]+cheque/i;
// const MANAGER_CHEQUE_KEY = 'manager-cheque-group';
// const MANAGER_CHEQUE_NAME = "Manager's Cheque";
 
export default class LWC04_TestDocuSignEmbeddedSigning extends NavigationMixin(LightningElement) {
 

   channel = 'In-App';
   channelPreview = 'Preview';
   @api recordId;   

    @track loadingSpinner = false;
    @track envelopeId;
    @track processingTime;
    @track resultLabel;
    @track statusMessage;
    startTime;

//     // View Documents table: the customer-SIGNED documents (Salesforce files on the Case)
//     // [{ key, documentId (ContentDocumentId), name, receivedOn, selected }] plus ONE Manager's Cheque group entry:
//     // { key: MANAGER_CHEQUE_KEY, isGroup: true, documentId (cheque 1), name, receivedOn, selected, expanded,
//     //   children: [{ key, documentId, name, fileName, receivedOn, selected }] }
//     // A row must be ticked before its Preview / Download buttons can be used. Ticking the group row ticks every cheque.
//     @track documents = [];
//     documentsEnvelopeId;
//     documentsStatus;
//     documentsNotice;                // message shown instead of the table (nothing signed yet, ...)
//     documentsCaseNumber;
//     // Preview All / Download All: the ticked documents joined into one PDF
//     pdfLib;                         // window.PDFLib once the static resource is loaded
//     combinedPdfUrl;                 // blob: URL of the combined PDF shown in the preview window
//     combinedPdfBlob;                // the same PDF, for the preview window's Download button
//     combinedPdfTitle;
//     showCombinedPreview = false;
//     combinedMaximized = false;      // Maximize: the PDF window covers the whole screen, without margins
//     showDocuments = false;

    isConnected = false;
    connectedCallback() {
        this.isConnected = true;
    }

    disconnectedCallback() {
//         this.releaseCombinedPdf();
        // stops any pack-download polling when the user leaves the page
        this.isConnected = false;
    }

    // ---------- Send for Signature (embedded signing session) ----------
    handleClick() {
        this.startProcessing();

        sendEnvelope({ recordId: this.recordId, channel: this.channel })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                this.resultLabel = 'Embedded signing session';
                return getEmbeddedSigningUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((signingUrl) => {
                this.stopProcessing();
                this.openInNewTab(signingUrl, 'DocuSign signing session');
            })
            .catch((error) => this.handleError(error));
    }

    // ---------- Preview Documents (draft, cannot be signed) ----------
    handlePreviewClick() {
        this.startProcessing();

        sendEnvelope({ recordId: this.recordId, channel: this.channelPreview })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                this.resultLabel = 'Preview (draft, not sent)';
                return getRecipientPreviewUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((previewUrl) => {
                this.stopProcessing();
                this.openInNewTab(previewUrl, 'DocuSign preview');
            })
            .catch((error) => this.handleError(error));
    }

    // ---------- Send to Customer by Email ----------
    async handleSendEmail() {
        let customer;
        try {
            this.loadingSpinner = true;
            customer = await getCustomerEmailDetails({ recordId: this.recordId });
        } catch (error) {
            this.handleError(error);
            return;
        }
        this.loadingSpinner = false;

        if (!customer || !customer.email) {
            this.showToast('No customer email', 'The customer has no email address on this Case. Add it before sending.', 'error');
            return;
        }

        const confirmed = await LightningConfirm.open({
            label: 'Send documents to customer',
            message: `DocuSign will email the full loan document pack to ${customer.name || 'the customer'} at ${customer.email} for signing. Continue?`,
            theme: 'warning'
        });
        if (!confirmed) {
            return;
        }

        this.startProcessing();
        try {
            const envelopeId = await sendEnvelopeToCustomerEmail({ recordId: this.recordId });
            if (!envelopeId) {
                throw new Error('The DocuSign envelope could not be sent. Check the System Action logs on the Case.');
            }
            this.envelopeId = envelopeId;
            this.resultLabel = `Sent by email to ${customer.email}`;
            this.stopProcessing();
            this.showToast('Documents sent', `DocuSign has emailed the loan documents to ${customer.email}.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    // ---------- Download Pack (unsigned, with pre-filled values) ----------
    async handleDownloadPack() {
        this.startProcessing();
        this.statusMessage = 'Preparing documents... this can take up to a minute.';
        try {
            const started = await startPackDownload({ recordId: this.recordId });
            this.envelopeId = started.envelopeId;
            //this.resultLabel = 'Unsigned loan pack';

            const result = await this.waitForPack(started.jobId);
            this.stopProcessing();
            this.downloadFile(result.contentDocumentId);
            this.showToast('Documents ready', `${result.title} is downloading and has been saved to the Case Files.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    async waitForPack(jobId) {
        for (let attempt = 0; attempt < POLL_MAX_ATTEMPTS; attempt++) {
            if (!this.isConnected) {
                throw new Error('Download stopped because the page was closed. The file will still be saved to the Case Files.');
            }
            // eslint-disable-next-line no-await-in-loop
            await this.wait(POLL_INTERVAL_MS);
            // eslint-disable-next-line no-await-in-loop
            const result = await getPackDownloadStatus({ jobId, recordId: this.recordId });
            if (result.status === 'Ready') {
                return result;
            }
            if (result.status === 'Failed') {
                throw new Error(result.message || 'The documents could not be downloaded.');
            }
        }
        throw new Error('The documents are taking longer than expected. When ready, they will appear in the Case Files.');
    }

    wait(ms) {
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        return new Promise((resolve) => setTimeout(resolve, ms));
    }

    downloadFile(contentDocumentId) {
        this[NavigationMixin.Navigate]({
            type: 'standard__webPage',
            attributes: { url: `/sfc/servlet.shepherd/document/download/${contentDocumentId}` }
        }, false);
    }

    // ---------- COMMENTED OUT: View Documents (replaced by the "Generate Documents" quick action, LWC newLoanDocusignDocs) ----------
//     // ---------- View Documents (the customer-signed documents received on the Case) ----------
//     async handleViewDocuments() {
//         this.startProcessing();
//         this.showDocuments = false;
//         this.documents = [];
//         this.documentsNotice = null;
//         this.statusMessage = 'Loading the signed documents...';
//         try {
//             const result = await getSignedDocuments({ recordId: this.recordId });
//             this.stopProcessing();
//             this.documentsEnvelopeId = result.envelopeId;
//             this.documentsStatus = result.status;
//             this.documentsCaseNumber = result.caseNumber;
//             this.documents = this.buildDocumentEntries(result.documents || []);
//             this.documentsNotice = this.signedNotice(result);
//             this.showDocuments = true;
//         } catch (error) {
//             this.handleError(error);
//         }
//     }

//     // Message shown in the window when there is no signed document to list
//     signedNotice(result) {
//         if (!result.hasEnvelope) {
//             return 'No DocuSign documents have been sent to the customer for this Case yet.';
//         }
//         if (!result.signed) {
//             return `The customer has not signed the documents yet (DocuSign status: ${result.status}). `
//                 + 'The signed documents will be shown here once the customer completes the signing.';
//         }
//         if (!result.documents || result.documents.length === 0) {
//             return 'The customer has signed the documents, but they have not been received in CRM yet. '
//                 + 'Please try again in a few minutes.';
//         }
//         return null;
//     }

//     get hasEnvelope() {
//         return !!this.documentsEnvelopeId;
//     }

//     closeDocuments() {
//         if (this.isBusy) {
//             return; // a document is being opened
//         }
//         this.closeCombinedPreview();
//         this.showDocuments = false;
//         this.documents = [];
//         this.documentsNotice = null;
//     }

//     handleModalKeydown(event) {
//         if (event.key === 'Escape' && !this.showCombinedPreview) {
//             this.closeDocuments();
//         }
//     }

//     // Groups the Manager's Cheque pages (one DocuSign document per page) into one entry, at the first cheque's position
//     buildDocumentEntries(documents) {
//         const entries = [];
//         let group = null;
//         documents.forEach((d) => {
//             if (MANAGER_CHEQUE_PATTERN.test(d.name || '')) {
//                 if (!group) {
//                     group = {
//                         key: MANAGER_CHEQUE_KEY,
//                         isGroup: true,
//                         documentId: d.contentDocumentId,
//                         name: MANAGER_CHEQUE_NAME,
//                         receivedOn: d.receivedOn,
//                         selected: false,
//                         expanded: false,
//                         children: []
//                     };
//                     entries.push(group);
//                 }
//                 group.children.push({ documentId: d.contentDocumentId, receivedOn: d.receivedOn });
//             } else {
//                 entries.push({
//                     key: d.contentDocumentId,
//                     documentId: d.contentDocumentId,
//                     name: d.name,
//                     receivedOn: d.receivedOn,
//                     selected: false
//                 });
//             }
//         });
//         if (group) {
//             const total = group.children.length;
//             group.children = group.children.map((c, i) => ({
//                 key: `cheque-${c.documentId}`,
//                 documentId: c.documentId,
//                 name: `Cheque ${i + 1} of ${total}`,
//                 fileName: `${MANAGER_CHEQUE_NAME} ${i + 1} of ${total}`,
//                 receivedOn: c.receivedOn,
//                 selected: false
//             }));
//         }
//         return entries;
//     }

//     get documentRows() {
//         const rows = [];
//         this.documents.forEach((d, index) => {
//             const actionsDisabled = !d.selected || this.isBusy;
//             if (d.isGroup) {
//                 const total = d.children.length;
//                 rows.push({
//                     ...d,
//                     serialNo: index + 1,
//                     rowClass: 'slds-hint-parent docs-group-row',
//                     actionsDisabled,
//                     pageLabel: total === 1 ? '1 page' : `${total} pages`,
//                     chevronIcon: d.expanded ? 'utility:chevrondown' : 'utility:chevronright',
//                     chevronLabel: d.expanded ? 'Hide the cheque pages' : 'Show each cheque page',
//                     actionTitle: `Opens Cheque 1 of ${total}. Expand the row to see each cheque.`
//                 });
//                 if (d.expanded) {
//                     d.children.forEach((c) => {
//                         rows.push({
//                             ...c,
//                             isChild: true,
//                             actionsDisabled: !c.selected || this.isBusy
//                         });
//                     });
//                 }
//             } else {
//                 rows.push({
//                     ...d,
//                     serialNo: index + 1,
//                     rowClass: 'slds-hint-parent',
//                     actionsDisabled,
//                     actionTitle: null
//                 });
//             }
//         });
//         return rows;
//     }

//     get hasDocuments() {
//         return this.documents.length > 0;
//     }

//     get allSelected() {
//         return this.documents.length > 0 && this.documents.every((d) => d.selected);
//     }

//     // The ticked documents in table order; ticked cheque pages in cheque order
//     get selectedFiles() {
//         const files = [];
//         this.documents.forEach((d) => {
//             if (d.isGroup) {
//                 d.children.filter((c) => c.selected).forEach((c) => files.push({ documentId: c.documentId, name: c.fileName }));
//             } else if (d.selected) {
//                 files.push({ documentId: d.documentId, name: d.name });
//             }
//         });
//         return files;
//     }

//     // Preview All / Download All are shown only when every document is ticked (see allSelected)
//     get combineDisabled() {
//         return this.isBusy || !this.allSelected;
//     }

//     get combinedFileName() {
//         return `Signed Documents${this.documentsCaseNumber ? ' - ' + this.documentsCaseNumber : ''}.pdf`;
//     }

//     async handlePreviewAll() {
//         const pdf = await this.buildCombinedPdf();
//         if (pdf) {
//             this.releaseCombinedPdf();
//             this.combinedPdfBlob = pdf.blob;
//             this.combinedPdfUrl = URL.createObjectURL(pdf.blob);
//             this.combinedPdfTitle = `${pdf.count} signed ${pdf.count === 1 ? 'document' : 'documents'} · ${pdf.pages} pages`;
//             this.showCombinedPreview = true;
//         }
//     }

//     async handleDownloadAll() {
//         const pdf = await this.buildCombinedPdf();
//         if (pdf) {
//             this.saveBlob(pdf.blob);
//             this.showToast('Downloading', `${this.combinedFileName} (${pdf.count} documents) is downloading to your computer.`, 'success');
//         }
//     }

//     // Download from the preview window: the PDF is already built
//     handleDownloadCombined() {
//         if (this.combinedPdfBlob) {
//             this.saveBlob(this.combinedPdfBlob);
//         }
//     }

//     get combinedContainerClass() {
//         return `slds-modal__container docs-modal docs-pdf-container${this.combinedMaximized ? ' docs-pdf-maximized' : ''}`;
//     }

//     get maximizeIcon() {
//         return this.combinedMaximized ? 'utility:contract' : 'utility:expand';
//     }

//     get maximizeLabel() {
//         return this.combinedMaximized ? 'Restore' : 'Maximize';
//     }

//     toggleCombinedMaximize() {
//         this.combinedMaximized = !this.combinedMaximized;
//     }

//     closeCombinedPreview() {
//         this.showCombinedPreview = false;
//         this.combinedMaximized = false;
//         this.releaseCombinedPdf();
//     }

//     handleCombinedKeydown(event) {
//         event.stopPropagation(); // Esc closes only the preview, not the documents window
//         if (event.key === 'Escape') {
//             this.closeCombinedPreview();
//         }
//     }

//     releaseCombinedPdf() {
//         if (this.combinedPdfUrl) {
//             URL.revokeObjectURL(this.combinedPdfUrl);
//             this.combinedPdfUrl = null;
//         }
//         this.combinedPdfBlob = null;
//     }

//     saveBlob(blob) {
//         const url = URL.createObjectURL(blob);
//         const link = document.createElement('a');
//         link.href = url;
//         link.download = this.combinedFileName;
//         document.body.appendChild(link);
//         link.click();
//         document.body.removeChild(link);
//         setTimeout(() => URL.revokeObjectURL(url), 60000);
//     }

//     /**
//      * Joins the ticked documents, in table order, into one PDF in the browser (pdf-lib).
//      * Each file's content comes from Apex, one file per call. A file that cannot be added is left out and named
//      * in a warning; nothing is returned when no file could be added.
//      * @returns {Promise<{blob: Blob, count: number, pages: number}|null>}
//      */
//     async buildCombinedPdf() {
//         const files = this.selectedFiles;
//         if (files.length === 0) {
//             this.showToast('Select documents', 'Tick the documents to put in the PDF first.', 'warning');
//             return null;
//         }
//         this.loadingSpinner = true;
//         const skipped = [];
//         let added = 0;
//         try {
//             if (!this.pdfLib) {
//                 this.statusMessage = 'Loading the PDF tools...';
//                 await loadScript(this, PDF_LIB);
//                 this.pdfLib = window.PDFLib;
//             }
//             const combined = await this.pdfLib.PDFDocument.create();
//             for (let i = 0; i < files.length; i++) {
//                 const file = files[i];
//                 this.statusMessage = `Adding document ${i + 1} of ${files.length}: ${file.name}...`;
//                 try {
//                     const base64 = await getSignedFileContent({ recordId: this.recordId, contentDocumentId: file.documentId });
//                     const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
//                     const source = await this.pdfLib.PDFDocument.load(bytes, { ignoreEncryption: true });
//                     const pages = await combined.copyPages(source, source.getPageIndices());
//                     pages.forEach((page) => combined.addPage(page));
//                     added++;
//                 } catch (error) {
//                     console.error(`Could not add ${file.name} to the combined PDF`, error);
//                     skipped.push((error && error.body && error.body.message) || file.name);
//                 }
//             }
//             if (added === 0) {
//                 throw new Error(`None of the documents could be added to the PDF. ${skipped.join(' ')}`);
//             }
//             this.statusMessage = 'Creating the PDF...';
//             // Title shown by the PDF viewer (otherwise it shows the random id of the temporary browser link)
//             combined.setTitle(this.combinedFileName.replace(/\.pdf$/i, ''), { showInWindowTitleBar: true });
//             const pdfBytes = await combined.save();
//             this.loadingSpinner = false;
//             this.statusMessage = null;
//             if (skipped.length > 0) {
//                 this.dispatchEvent(new ShowToastEvent({
//                     title: `${skipped.length} ${skipped.length === 1 ? 'document was' : 'documents were'} left out of the PDF`,
//                     message: skipped.join(' '),
//                     variant: 'warning',
//                     mode: 'sticky'
//                 }));
//             }
//             return { blob: new Blob([pdfBytes], { type: 'application/pdf' }), count: added, pages: combined.getPageCount() };
//         } catch (error) {
//             this.handleError(error);
//             return null;
//         }
//     }

//     get chequeGroup() {
//         return this.documents.find((d) => d.isGroup);
//     }

//     get selectionSummary() {
//         const count = this.documents.filter((d) => d.selected).length;
//         const group = this.chequeGroup;
//         const chequesTicked = group ? group.children.filter((c) => c.selected).length : 0;
//         let summary = count === 1 ? '1 document selected' : `${count} documents selected`;
//         if (count === 0) {
//             summary = 'No documents selected';
//         }
//         if (group && chequesTicked > 0) {
//             summary += ` · ${chequesTicked} of ${group.children.length} Manager's Cheques selected`;
//         }
//         return summary;
//     }

//     // Ticking / unticking the Manager's Cheque row ticks / unticks every cheque page
//     handleDocumentSelect(event) {
//         const key = event.target.dataset.key;
//         const checked = event.target.checked;
//         this.documents = this.documents.map((d) => (d.key === key ? this.withSelection(d, checked) : d));
//     }

//     // One cheque page; the group row shows as ticked when all cheque pages are ticked
//     handleChequeSelect(event) {
//         const key = event.target.dataset.key;
//         const checked = event.target.checked;
//         this.documents = this.documents.map((d) => {
//             if (!d.isGroup) {
//                 return d;
//             }
//             const children = d.children.map((c) => (c.key === key ? { ...c, selected: checked } : c));
//             return { ...d, children, selected: children.every((c) => c.selected) };
//         });
//     }

//     handleSelectAll(event) {
//         const checked = event.target.checked;
//         this.documents = this.documents.map((d) => this.withSelection(d, checked));
//     }

//     withSelection(entry, checked) {
//         if (entry.isGroup) {
//             return { ...entry, selected: checked, children: entry.children.map((c) => ({ ...c, selected: checked })) };
//         }
//         return { ...entry, selected: checked };
//     }

//     handleToggleGroup() {
//         this.documents = this.documents.map((d) => (d.isGroup ? { ...d, expanded: !d.expanded } : d));
//     }

//     handleDocumentPreview(event) {
//         this.openDocument(event.target.dataset.id, 'preview');
//     }

//     handleDocumentDownload(event) {
//         this.openDocument(event.target.dataset.id, 'download');
//     }

//     // The document (or one cheque page) with this DocuSign id, and whether its row is ticked
//     findDocument(documentId) {
//         for (const d of this.documents) {
//             if (d.isGroup) {
//                 const page = d.children.find((c) => c.documentId === documentId);
//                 if (page) {
//                     return { documentId, name: page.fileName, selected: page.selected };
//                 }
//             } else if (d.documentId === documentId) {
//                 return d;
//             }
//         }
//         return null;
//     }

//     // The signed document is a Salesforce file on the Case: open it directly (no DocuSign call)
//     openDocument(documentId, mode) {
//         const doc = this.findDocument(documentId);
//         if (!doc || !doc.selected) {
//             this.showToast('Select the document', 'Tick the checkbox of the document first.', 'warning');
//             return;
//         }
//         if (mode === 'preview') {
//             this.previewFile(doc.documentId);
//         } else {
//             this.downloadFile(doc.documentId);
//             this.showToast('Downloading', `${doc.name} is downloading to your computer.`, 'success');
//         }
//     }

//     previewFile(contentDocumentId) {
//         this[NavigationMixin.Navigate]({
//             type: 'standard__namedPage',
//             attributes: { pageName: 'filePreview' },
//             state: { selectedRecordId: contentDocumentId }
//         });
//     }

    // ---------- helpers ----------
    openInNewTab(url, description) {
        const newWindow = window.open(url, '_blank');
        if (newWindow) {
            newWindow.focus();
        } else {
            this.showToast('Pop-up blocked', `Allow pop-ups for Salesforce to open the ${description}.`, 'warning');
        }
    }

    get isBusy() {
        return this.loadingSpinner;
    }

    startProcessing() {
        this.loadingSpinner = true;
        this.envelopeId = null;
        this.processingTime = null;
        this.resultLabel = null;
        this.statusMessage = null;
        this.startTime = performance.now();
    }

    stopProcessing() {
        this.processingTime = ((performance.now() - this.startTime) / 1000).toFixed(2);
        this.loadingSpinner = false;
        this.statusMessage = null;
    }

    handleError(error) {
        this.loadingSpinner = false;
        this.statusMessage = null;
        const message = (error && error.body && error.body.message) || (error && error.message) || 'Unknown error';
        console.error('DocuSign error:', error);
        this.showToast('DocuSign error', message, 'error');
    }

    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
